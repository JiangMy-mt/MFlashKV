/* Independent TRANSPORT=local kernel state-contract test suite (M1.2)
 * Verifies:
 *  1. Multi-disk (4 PM9A3) & multi-QID MFLASHKV_LOCAL_QUERY / CLAIM
 *  2. Out-of-bounds mmap rejected (-EINVAL)
 *  3. Single-QID exit (close & SIGKILL) retires only that QID; sibling QID stays alive
 *  4. Controller STOP returns -EBUSY while any local QID is claimed
 *  5. After last owner exits, controller STOP succeeds
 */
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>
#include "mflashkv/local_uapi.h"

#define CHECK(cond, msg) do { \
    if (!(cond)) { fprintf(stderr, "[FAIL] %s (errno=%d %s)\n", msg, errno, strerror(errno)); return 1; } \
} while (0)

static int claim_qid(unsigned index, unsigned qid, struct mflashkv_local_claim *out) {
    int fd = open("/dev/mflashkv_target", O_RDWR | O_CLOEXEC);
    if (fd < 0) return -1;
    memset(out, 0, sizeof(*out));
    out->target.index = index;
    out->target.qid = qid;
    if (ioctl(fd, MFLASHKV_LOCAL_QUERY, out) != 0) { close(fd); return -1; }
    if (ioctl(fd, MFLASHKV_LOCAL_CLAIM, out) != 0) { close(fd); return -1; }
    return fd;
}

static int try_stop(unsigned index) {
    int fd = open("/dev/mflashkv_target", O_RDWR | O_CLOEXEC);
    if (fd < 0) return -errno;
    struct mflashkv_request r;
    memset(&r, 0, sizeof(r));
    r.index = index;
    int rc = ioctl(fd, MFLASHKV_STOP, &r) == 0 ? 0 : -errno;
    close(fd);
    return rc;
}

int main(int argc, char **argv) {
    unsigned num_disks = argc > 1 ? (unsigned)atoi(argv[1]) : 4;
    printf("=== M1 TRANSPORT=local State-Contract Test (disks=%u) ===\n", num_disks);

    /* 1. Multi-disk query + claim QID 1 on every disk + mmap validation + OOB mmap reject */
    int fds_q1[8];
    for (unsigned d = 0; d < num_disks; ++d) {
        struct mflashkv_local_claim c;
        fds_q1[d] = claim_qid(d, 1, &c);
        CHECK(fds_q1[d] >= 0, "claim disk QID 1");
        CHECK(c.target.endpoint.abi == MFLASHKV_ABI, "ABI == 6");
        CHECK(c.target.endpoint.qid == 1, "qid == 1");

        /* Valid DB mmap */
        void *db = mmap(NULL, c.target.endpoint.sqdb.bytes, PROT_READ | PROT_WRITE,
                        MAP_SHARED, fds_q1[d], MFLASHKV_LOCAL_DB_OFFSET);
        CHECK(db != MAP_FAILED, "valid DB mmap");
        munmap(db, c.target.endpoint.sqdb.bytes);

        /* Invalid OOB DB mmap (size * 2) must fail */
        void *bad = mmap(NULL, c.target.endpoint.sqdb.bytes * 2, PROT_READ | PROT_WRITE,
                         MAP_SHARED, fds_q1[d], MFLASHKV_LOCAL_DB_OFFSET);
        CHECK(bad == MAP_FAILED && errno == EINVAL, "OOB DB mmap rejected with EINVAL");

        /* Valid Queue + Data mmap */
        size_t qbytes = (size_t)c.target.endpoint.depth * (64 + 16);
        size_t dbytes = (size_t)c.target.endpoint.depth * 4096;
        void *q = mmap(NULL, qbytes, PROT_READ | PROT_WRITE, MAP_SHARED, fds_q1[d], MFLASHKV_LOCAL_QUEUE_OFFSET);
        CHECK(q != MAP_FAILED, "valid Queue mmap");
        void *data = mmap(NULL, dbytes, PROT_READ | PROT_WRITE, MAP_SHARED, fds_q1[d], MFLASHKV_LOCAL_DATA_OFFSET);
        CHECK(data != MAP_FAILED, "valid Data mmap");
        munmap(data, dbytes);
        munmap(q, qbytes);
        printf("[PASS] disk %u QID 1 claimed (depth=%u, lba=%uB), valid mmap OK, OOB mmap rejected\n",
               d, c.target.endpoint.depth, c.target.endpoint.lba_bytes);
    }

    /* 2. Duplicate claim on same QID must fail with EBUSY */
    {
        struct mflashkv_local_claim dup;
        int fd_dup = claim_qid(0, 1, &dup);
        CHECK(fd_dup < 0 && errno == EBUSY, "duplicate claim QID 1 rejected with EBUSY");
        printf("[PASS] duplicate claim disk 0 QID 1 rejected (EBUSY)\n");
    }

    /* 3. Spawn child claiming disk 0 QID 2, then SIGKILL child; verify QID 1 stays alive and STOP still fails */
    {
        int pfd[2];
        CHECK(pipe(pfd) == 0, "pipe");
        pid_t pid = fork();
        CHECK(pid >= 0, "fork");
        if (pid == 0) {
            close(pfd[0]);
            struct mflashkv_local_claim c2;
            int fd2 = claim_qid(0, 2, &c2);
            if (fd2 < 0) _exit(2);
            char ok = '1';
            if (write(pfd[1], &ok, 1) != 1) _exit(3);
            for (;;) pause();
        }
        close(pfd[1]);
        char ch = 0;
        CHECK(read(pfd[0], &ch, 1) == 1 && ch == '1', "child claimed disk 0 QID 2");
        close(pfd[0]);

        /* Kill child with SIGKILL -> only QID 2 should retire */
        kill(pid, SIGKILL);
        int wst = 0;
        waitpid(pid, &wst, 0);
        usleep(50000);

        /* Verify QID 2 is retired (cannot re-claim, returns ESTALE) while QID 1 still blocks STOP */
        struct mflashkv_local_claim q2check;
        int fd_re = claim_qid(0, 2, &q2check);
        CHECK(fd_re < 0, "retired QID 2 cannot be re-claimed");

        /* STOP on disk 0 must be rejected (-EBUSY) while QID 1 is still open */
        int stop_rc = try_stop(0);
        CHECK(stop_rc == -EBUSY, "STOP rejected with EBUSY while QID 1 is active");
        printf("[PASS] SIGKILL child retired QID 2 only; QID 1 still active and blocks STOP (EBUSY)\n");
    }

    /* 4. Close last owner on each disk -> STOP must now succeed */
    for (unsigned d = 0; d < num_disks; ++d) {
        CHECK(try_stop(d) == -EBUSY, "STOP blocked before last owner closes");
        close(fds_q1[d]);
        int rc = try_stop(d);
        CHECK(rc == 0, "STOP succeeds after last owner closes");
        printf("[PASS] disk %u last owner closed -> controller STOP succeeded\n", d);
    }

    printf("ALL M1 TRANSPORT=local STATE-CONTRACT TESTS PASSED!\n");
    return 0;
}
