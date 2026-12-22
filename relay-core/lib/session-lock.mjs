// dsh's per-session write lock, taken the way dsh takes it: a non-blocking flock on `session.lock`.
// Holding it while a log is replaced keeps dsh from opening the session halfway through. Node has
// no flock, so a small perl process holds the descriptor; perl ships with macOS and the sandbox.
import { spawn } from 'node:child_process'
import { join } from 'node:path'

const HOLD = String.raw`
use Fcntl qw(:flock);
$| = 1;
open(my $lock, '>>', $ARGV[0]) or exit 3;
flock($lock, LOCK_EX | LOCK_NB) or exit 1;
print "locked\n";
<STDIN>;
`
const LOCK_FILE = 'session.lock'

/**
 * Runs `work` while holding the session's lock. Returns `{ held: false }` when dsh holds it, or
 * when the lock can't be checked: replacing a log nobody vouched for could corrupt the session.
 * The lock file is never removed, because later lockers must agree on its inode.
 */
export function withSessionLock(sessionDir, work) {
  return new Promise((resolve, reject) => {
    const holder = spawn('perl', ['-e', HOLD, join(sessionDir, LOCK_FILE)], { stdio: ['pipe', 'pipe', 'ignore'] })
    let started = false
    holder.on('error', () => { if (!started) resolve({ held: false }) })
    holder.on('exit', () => { if (!started) resolve({ held: false }) })
    holder.stdout.once('data', async () => {
      started = true
      try {
        resolve({ held: true, value: await work() })
      } catch (error) {
        reject(error)
      } finally {
        holder.stdin.end()
      }
    })
  })
}
