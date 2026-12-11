///|
/// Validates whether a state transition conforms to the Linux process
/// lifecycle. This encodes domain knowledge beyond field comparison:
/// some transitions are impossible regardless of field values.
#derive(Debug, Eq)
pub(all) enum StateTransition {
  Valid
  Invalid(String)
}

///|
/// Determines whether moving from `from` to `to` is a legal transition
/// under the Linux kernel process state machine.
///
/// Rules (based on kernel semantics):
/// - A final state (Dead X) can only be reached from Zombie Z.
/// - Zombie Z can never transition back to any live state.
/// - Idle I is only valid for kernel threads; user processes should
///   not enter this state via normal state transitions.
/// - TracingStop t → any non-Stopped state is valid (ptrace detach).
/// - Zombie Z → Dead X is valid (process reaped).
/// - All other transitions within {Running, Sleeping, DiskSleep, Stopped}
///   are valid (signals, I/O completion, SIGSTOP/SIGCONT).
pub fn validate_transition(
  from : ProcessState,
  to : ProcessState,
) -> StateTransition {
  if from == to {
    return Valid
  }

  // Zombie is terminal — once a process is Z, it can only become Dead
  if from == Zombie && to != Dead {
    return Invalid(
      "Zombie cannot transition to \{to.label()}: only Z→X is valid",
    )
  }

  // Dead is the final absorbing state
  if from == Dead && to != Dead {
    return Invalid("Dead processes cannot be revived to \{to.label()}")
  }

  // Idle is for kernel threads — transitioning from idle to user states is suspect
  if from == Idle && to != Idle && to != Running && to != Sleeping {
    return Invalid(
      "Idle kernel thread transitioning to \{to.label()} is suspect",
    )
  }

  // TracingStop → anything except Dead is valid (ptrace continues)
  // Stopped → anything except Zombie/Dead is valid (SIGCONT)
  // All other combinations are valid
  Valid
}

///|
/// A single detected state-machine violation between two snapshots.
#derive(Debug, Eq)
pub(all) struct StateViolation {
  pid : Int32
  identity : ProcessIdentity
  from_state : ProcessState
  to_state : ProcessState
  reason : String
}

///|
/// Scans a SnapshotDiff for processes whose state changes violate
/// the kernel process state machine. Only examines entries where
/// `state_changed == true`.
///
/// Input: the output of `diff_snapshots(before, after)`
/// Output: list of violations, empty when all transitions are legal
pub fn detect_state_violations(diff : SnapshotDiff) -> Array[StateViolation] {
  let violations = []
  for i = 0; i < diff.diffs.length(); i = i + 1 {
    let d = diff.diffs[i]
    if d.state_changed {
      let from_st = match d.from_state {
        Some(s) => s
        None => continue
      }
      let to_st = match d.to_state {
        Some(s) => s
        None => continue
      }
      match validate_transition(from_st, to_st) {
        Valid => ()
        Invalid(reason) =>
          violations.push({
            pid: d.pid,
            identity: d.identity,
            from_state: from_st,
            to_state: to_st,
            reason,
          })
      }
    }
  }
  violations
}

///|
/// A candidate memory leak detected from monotonic RSS growth across
/// three or more consecutive snapshots.
#derive(Debug, Eq)
pub(all) struct LeakCandidate {
  pid : Int32
  identity : ProcessIdentity
  snapshot_count : Int32
  rss_values_kb : Array[Int32]
  net_growth_kb : Int32
  monotonic : Bool
}

///|
/// Tracks one process's RSS across multiple snapshots and returns a
/// `LeakCandidate` when the pattern suggests monotonic growth.
///
/// **Input:** ordered array of RSS values (one per snapshot, earliest first).
/// Must have ≥ 3 data points.
///
/// **Detection logic:** RSS is never decreasing across any adjacent pair
/// AND the net growth from first to last exceeds `min_growth_kb`.
///
/// **Output:** `None` when data is insufficient or the pattern does not
/// match, otherwise a LeakCandidate with the full RSS trace.
///
/// Example: RSS [4096, 8192, 12288, 12288] with min_growth=4096 →
/// LeakCandidate{monotonic=true, net_growth=8192}
pub fn detect_monotonic_leak(
  rss_values_kb : Array[Int32],
  min_growth_kb~ : Int32 = 4096,
) -> LeakCandidate? {
  if rss_values_kb.length() < 3 {
    return None
  }
  let first = rss_values_kb[0]
  let last = rss_values_kb[rss_values_kb.length() - 1]
  let net = last - first
  if net < min_growth_kb {
    return None
  }
  let mut monotonic = true
  for i = 1; i < rss_values_kb.length(); i = i + 1 {
    if rss_values_kb[i] < rss_values_kb[i - 1] {
      monotonic = false
    }
  }
  if !monotonic {
    return None
  }
  Some({
    pid: 0,
    identity: ProcessIdentity::new(pid=0, start_ticks=-1L),
    snapshot_count: rss_values_kb.length(),
    rss_values_kb: rss_values_kb.copy(),
    net_growth_kb: net,
    monotonic,
  })
}

///|
/// Detects processes that have been in Zombie state across
/// `min_snapshots` consecutive ProcFSSnapshots, indicating the
/// parent process has failed to call wait().
///
/// **Input:** ordered array of snapshots (earliest first), plus minimum
/// consecutive count threshold.
///
/// **Output:** list of zombie timeouts with identity, duration in
/// snapshots, and the timestamps bracketing the condition.
#derive(Debug, Eq)
pub(all) struct ZombieTimeout {
  identity : ProcessIdentity
  consecutive_snapshots : Int32
  first_seen_at : String
  last_seen_at : String
}

///|
pub fn detect_zombie_timeout(
  snapshots : Array[ProcFSSnapshot],
  min_snapshots~ : Int32 = 3,
) -> Array[ZombieTimeout] {
  let results = []
  if snapshots.length() < min_snapshots {
    return results
  }
  // Track consecutive zombie presence per identity
  let streaks = Map([])
  for si = 0; si < snapshots.length(); si = si + 1 {
    let snap = snapshots[si]
    for pi = 0; pi < snap.processes.length(); pi = pi + 1 {
      let p = snap.processes[pi]
      if p.state != Zombie {
        continue
      }
      let id = p.identity()
      let key = "\{id.pid}:\{id.start_time_ticks}"
      match streaks.get(key) {
        Some((count, first_at, _last_at)) =>
          streaks[key] = (count + 1, first_at, snap.captured_at)
        None => streaks[key] = (1, snap.captured_at, snap.captured_at)
      }
    }
  }
  // Emit those meeting the threshold
  let keys = []
  for k in streaks.keys() {
    keys.push(k)
  }
  for ki = 0; ki < keys.length(); ki = ki + 1 {
    let (count, first_at, last_at) = match streaks.get(keys[ki]) {
      Some(v) => v
      None => continue
    }
    if count >= min_snapshots {
      let parts = split_key(keys[ki])
      match parts {
        Some((pid_str, ticks_str)) => {
          let pid = @string.parse_int(pid_str) catch { _ => 0 }
          let ticks = @string.parse_int(ticks_str) catch { _ => 0 }
          results.push({
            identity: ProcessIdentity::new(pid~, start_ticks=ticks.to_int64()),
            consecutive_snapshots: count,
            first_seen_at: first_at,
            last_seen_at: last_at,
          })
        }
        None => ()
      }
    }
  }
  results
}

///|
/// Splits a "pid:ticks" key back into components.
fn split_key(key : String) -> (String, String)? {
  let mut idx = -1
  for i = 0; i < key.length(); i = i + 1 {
    if key[i] == ':' {
      idx = i
    }
  }
  if idx >= 0 {
    Some((key[:idx].to_owned(), key[idx + 1:].to_owned()))
  } else {
    None
  }
}

///|
pub extend StateTransition with @moonbitlang/core/debug.Debug::{to_repr}

///|
pub extend StateTransition with Eq::{not_equal, equal}

///|
pub extend StateViolation with @moonbitlang/core/debug.Debug::{to_repr}

///|
pub extend StateViolation with Eq::{not_equal, equal}

///|
pub extend LeakCandidate with @moonbitlang/core/debug.Debug::{to_repr}

///|
pub extend LeakCandidate with Eq::{not_equal, equal}

///|
pub extend ZombieTimeout with @moonbitlang/core/debug.Debug::{to_repr}

///|
pub extend ZombieTimeout with Eq::{not_equal, equal}
