///|
/// The degree of confidence in a causal attribution.
#derive(Debug, Eq)
pub(all) enum CausalConfidence {
  /// Parent failed in snapshot t_i, child failed in t_j where j > i.
  /// Temporal ordering is confirmed by multi-snapshot evidence.
  ConfirmedCascade
  /// Parent and child both failed within the same pairwise interval.
  /// Could be external cause (OOM killer, SIGKILL broadcast), cannot
  /// distinguish cascade from coincidence without more snapshots.
  SameWindow
  /// Parent and child both failed but across disjoint time windows
  /// or in reverse temporal order — no causal link.
  Independent
}

///|
/// A single process failure event with its temporal position.
#derive(Debug, Eq)
pub(all) struct ProcessEvent {
  identity : ProcessIdentity
  pid : Int32
  name : String
  ppid : Int32
  from_state : ProcessState
  to_state : ProcessState
  /// The 0-based snapshot index where this failure was first observed.
  first_failure_at : Int32
  exited : Bool
  became_zombie : Bool
}

///|
/// A parent-child pair with a causal verdict.
#derive(Debug, Eq)
pub(all) struct CausalLink {
  parent : ProcessEvent
  child : ProcessEvent
  confidence : CausalConfidence
}

///|
/// Result of time-series causal analysis across ≥ 2 snapshots.
#derive(Debug, Eq)
pub(all) struct CausalReport {
  snapshots : Array[String]
  links : Array[CausalLink]
  /// Processes that failed but have no failed parent in any snapshot.
  isolated : Array[ProcessEvent]
}

///|
/// Returns all child identities whose ppid maps to `parent_identity`.
fn find_children(
  snapshot : ProcFSSnapshot,
  parent_identity : ProcessIdentity,
) -> Array[ProcessIdentity] {
  let result = []
  for i = 0; i < snapshot.processes.length(); i = i + 1 {
    let p = snapshot.processes[i]
    match find_by_pid(snapshot, p.ppid) {
      Some(par) =>
        if par.identity().same_instance(parent_identity) {
          result.push(p.identity())
        }
      None => ()
    }
  }
  result
}

///|
/// Returns the index of the first snapshot where `identity` exists
/// and satisfies `predicate`, or -1 if never.
fn first_snapshot_where(
  snapshots : Array[ProcFSSnapshot],
  identity : ProcessIdentity,
  predicate : (Process) -> Bool,
) -> Int32 {
  for si = 0; si < snapshots.length(); si = si + 1 {
    match find_by_identity(snapshots[si], identity) {
      Some(p) => if predicate(p) { return si } else { () }
      None => ()
    }
  }
  -1
}

///|
/// Returns the index of the first snapshot where `identity` is absent
/// (process exited), or -1 if present throughout.
fn first_absent_at(
  snapshots : Array[ProcFSSnapshot],
  identity : ProcessIdentity,
) -> Int32 {
  for si = 0; si < snapshots.length(); si = si + 1 {
    match find_by_identity(snapshots[si], identity) {
      Some(_) => ()
      None => return si
    }
  }
  -1
}

///|

///|
/// Returns the earliest failure indicator: exit time or terminal-state time.
/// Returns -1 when neither is set (process never failed).
fn fail_time(terminal_time : Int32, exit_time : Int32) -> Int32 {
  if terminal_time < 0 && exit_time < 0 {
    return -1
  }
  if terminal_time < 0 {
    return exit_time
  }
  if exit_time < 0 {
    return terminal_time
  }
  if exit_time < terminal_time {
    exit_time
  } else {
    terminal_time
  }
}

///|
/// Returns true when a process is in a terminal/failure state.
fn is_terminal(p : Process) -> Bool {
  p.state == Zombie || p.state == Dead
}

///|
/// Finds the parent of `identity` in a snapshot, or None.
fn find_parent(
  snapshot : ProcFSSnapshot,
  identity : ProcessIdentity,
) -> ProcessIdentity? {
  match find_by_identity(snapshot, identity) {
    Some(p) =>
      match find_by_pid(snapshot, p.ppid) {
        Some(parent) => Some(parent.identity())
        None => None
      }
    None => None
  }
}

///|
/// Time-series causal analysis across ≥ 2 consecutive snapshots.
///
/// **Algorithm (temporal ordering):**
/// 1. Track each process across all snapshots. Record the snapshot index
///    where it first enters Zombie/Dead or first disappears.
/// 2. For each pair (parent, child) linked by ppid in any snapshot:
///    a. If parent fails at snapshot t_i and child fails at t_j where
///       j > i → `ConfirmedCascade` (parent failed first in observable time).
///    b. If both fail at the same snapshot index (t_i == t_j) →
///       `SameWindow` — could be external cause (OOM killer), cannot
///       attribute to cascade without finer-grained evidence.
///    c. If child fails before parent → `Independent`.
/// 3. Processes with no failed parent are classified as `isolated`.
///
/// **Input:** Array of snapshots in temporal order (≥ 2).
///
/// **Example (Confirmed):**
///   T1: parent(R) child(R)   T2: parent(Z) child(R)   T3: parent(Z) child(Z)
///   → parent failed at index 1, child at index 2 → ConfirmedCascade
///
/// **Example (SameWindow):**
///   T1: parent(R) child(R)   T2: parent(Z) child(Z)
///   → both failed at index 1, cannot distinguish cascade from OOM kill
pub fn backtrack_timeseries(snapshots : Array[ProcFSSnapshot]) -> CausalReport {
  let n = snapshots.length()
  let links : Array[CausalLink] = []
  let seen_pair : Array[(ProcessIdentity, ProcessIdentity)] = []
  let accounted_ids : Array[ProcessIdentity] = []

  // Phase 1: For each snapshot, examine all parent-child pairs
  for si = 0; si < n; si = si + 1 {
    let snap = snapshots[si]
    // Check each process in this snapshot as a potential parent
    for pi = 0; pi < snap.processes.length(); pi = pi + 1 {
      let parent = snap.processes[pi]
      // Find children of this parent
      let kids = find_children(snap, parent.identity())
      for ki = 0; ki < kids.length(); ki = ki + 1 {
        let child_id = kids[ki]
        // Skip already-seen pairs
        let mut already = false
        let pair_key = (parent.identity(), child_id)
        for pk = 0; pk < seen_pair.length(); pk = pk + 1 {
          if seen_pair[pk].0.same_instance(pair_key.0) &&
            seen_pair[pk].1.same_instance(pair_key.1) {
            already = true
          }
        }
        if already {
          continue
        }
        seen_pair.push(pair_key)

        // Find parent's failure time (earliest of exit or terminal state)
        let parent_fail = first_snapshot_where(
          snapshots,
          parent.identity(),
          is_terminal,
        )
        let parent_exit = first_absent_at(snapshots, parent.identity())
        let parent_fail_time = fail_time(parent_fail, parent_exit)
        if parent_fail_time < 0 {
          continue
        }

        // Find child's failure time
        let child_fail = first_snapshot_where(snapshots, child_id, is_terminal)
        let child_exit = first_absent_at(snapshots, child_id)
        let child_fail_time = fail_time(child_fail, child_exit)
        if child_fail_time < 0 {
          // Child never failed — skip
          continue
        }

        // Determine confidence
        let confidence = if child_fail_time > parent_fail_time {
          ConfirmedCascade
        } else if child_fail_time == parent_fail_time {
          SameWindow
        } else {
          // child_fail_time < parent_fail_time — reverse order
          Independent
        }

        let parent_event = build_evt(
          parent.identity(),
          snapshots,
          parent_fail_time,
        )
        let child_event = build_evt(child_id, snapshots, child_fail_time)
        links.push({ parent: parent_event, child: child_event, confidence, })

        // Mark both as accounted
        accounted_ids.push(parent.identity())
        accounted_ids.push(child_id)
      }
    }
  }

  // Phase 2: Find isolated failures — processes that failed but have
  // no parent-child link
  let isolated : Array[ProcessEvent] = []
  for si = 0; si < n; si = si + 1 {
    let snap = snapshots[si]
    for pi = 0; pi < snap.processes.length(); pi = pi + 1 {
      let p = snap.processes[pi]
      let p_fail = first_snapshot_where(snapshots, p.identity(), is_terminal)
      let p_exit = first_absent_at(snapshots, p.identity())
      let fail_t = fail_time(p_fail, p_exit)
      if fail_t < 0 {
        continue
      }
      // Check if already in a link
      let mut in_link = false
      for ai = 0; ai < accounted_ids.length(); ai = ai + 1 {
        if accounted_ids[ai].same_instance(p.identity()) {
          in_link = true
        }
      }
      if in_link {
        continue
      }
      let parent_id = find_parent(snap, p.identity())
      match parent_id {
        Some(pid) => {
          let parent_fail = first_snapshot_where(snapshots, pid, is_terminal)
          let parent_exit = first_absent_at(snapshots, pid)
          let pfail_time = fail_time(parent_fail, parent_exit)
          if pfail_time < 0 {
            // Parent healthy — child failed independently
            isolated.push(build_evt(p.identity(), snapshots, fail_t))
          }
          // If parent also failed, it will be caught in a link — skip
        }
        None =>
          // No parent found — orphan at system level
          isolated.push(build_evt(p.identity(), snapshots, fail_t))
      }
      accounted_ids.push(p.identity())
    }
  }

  // Collect snapshot timestamps
  let snap_names : Array[String] = []
  for si = 0; si < n; si = si + 1 {
    snap_names.push(snapshots[si].captured_at)
  }

  { snapshots: snap_names, links, isolated, }
}

///|
/// Builds a ProcessEvent for a process that failed at the given snapshot index.
fn build_evt(
  identity : ProcessIdentity,
  snapshots : Array[ProcFSSnapshot],
  fail_time : Int32,
) -> ProcessEvent {
  // Get from_state from the snapshot before failure, or the first available
  let mut from_state = ProcessState::Running
  let mut to_state = ProcessState::Dead
  let mut exited = false
  let mut became_zombie = false
  let mut name = "?"
  let mut ppid = 0

  // Look at the snapshot at fail_time to determine what happened
  if fail_time < snapshots.length() {
    let procs = snapshots[fail_time].processes
    let mut found = false
    for i = 0; i < procs.length(); i = i + 1 {
      if procs[i].identity().same_instance(identity) {
        to_state = procs[i].state
        name = procs[i].name
        ppid = procs[i].ppid
        became_zombie = procs[i].state == Zombie
        found = true
      }
    }
    if !found {
      // Process exited (absent from this snapshot)
      exited = true
      // Get info from previous snapshot
      if fail_time > 0 {
        let prev = snapshots[fail_time - 1]
        for i = 0; i < prev.processes.length(); i = i + 1 {
          if prev.processes[i].identity().same_instance(identity) {
            name = prev.processes[i].name
            ppid = prev.processes[i].ppid
            from_state = prev.processes[i].state
          }
        }
      }
    }
  }

  // Determine from_state from the snapshot before failure
  if !exited && fail_time > 0 {
    let prev = snapshots[fail_time - 1]
    for i = 0; i < prev.processes.length(); i = i + 1 {
      if prev.processes[i].identity().same_instance(identity) {
        from_state = prev.processes[i].state
      }
    }
  }

  {
    identity,
    pid: identity.pid,
    name,
    ppid,
    from_state,
    to_state,
    first_failure_at: fail_time,
    exited,
    became_zombie,
  }
}

///|
/// Produces a human-readable narrative of the causal analysis.
pub fn CausalReport::narrative(self : CausalReport) -> String {
  let lines : Array[String] = []
  lines.push("Causal analysis across \{self.snapshots.length()} snapshots")

  if self.links.length() == 0 && self.isolated.length() == 0 {
    lines.push("  No failures detected.")
    return join_forensics_lines(lines)
  }

  // Group links by confidence
  let confirmed : Array[CausalLink] = []
  let same_win : Array[CausalLink] = []
  let indep : Array[CausalLink] = []
  for i = 0; i < self.links.length(); i = i + 1 {
    match self.links[i].confidence {
      ConfirmedCascade => confirmed.push(self.links[i])
      SameWindow => same_win.push(self.links[i])
      Independent => indep.push(self.links[i])
    }
  }

  if confirmed.length() > 0 {
    lines.push("  CONFIRMED CASCADES:")
    for i = 0; i < confirmed.length(); i = i + 1 {
      let l = confirmed[i]
      lines.push(
        "    pid \{l.parent.pid}(\{l.parent.name}) \{l.parent.from_state.label()}→\{l.parent.to_state.label()} @t=\{l.parent.first_failure_at}",
      )
      lines.push(
        "      → pid \{l.child.pid}(\{l.child.name}) \{l.child.from_state.label()}→\{l.child.to_state.label()} @t=\{l.child.first_failure_at}",
      )
    }
  }

  if same_win.length() > 0 {
    lines.push("  SAME-WINDOW (indistinguishable from external cause):")
    for i = 0; i < same_win.length(); i = i + 1 {
      let l = same_win[i]
      lines.push(
        "    pid \{l.parent.pid}(\{l.parent.name}) and \{l.child.pid}(\{l.child.name}) both failed @t=\{l.parent.first_failure_at}",
      )
    }
  }

  if indep.length() > 0 {
    lines.push("  INDEPENDENT (no temporal ordering):")
    for i = 0; i < indep.length(); i = i + 1 {
      let l = indep[i]
      lines.push(
        "    pid \{l.parent.pid}(\{l.parent.name}) @t=\{l.parent.first_failure_at}, pid \{l.child.pid}(\{l.child.name}) @t=\{l.child.first_failure_at}",
      )
    }
  }

  if self.isolated.length() > 0 {
    lines.push("  ISOLATED (no failed parent):")
    for i = 0; i < self.isolated.length(); i = i + 1 {
      let e = self.isolated[i]
      lines.push(
        "    pid \{e.pid} (\{e.name}) \{e.from_state.label()}→\{e.to_state.label()} @t=\{e.first_failure_at}",
      )
    }
  }

  join_forensics_lines(lines)
}

///|
fn join_forensics_lines(lines : Array[String]) -> String {
  let mut result = ""
  for i = 0; i < lines.length(); i = i + 1 {
    result = result + lines[i]
    if i < lines.length() - 1 {
      result = result + "\n"
    }
  }
  result
}

///|
pub extend CausalConfidence with @moonbitlang/core/debug.Debug::{to_repr}

///|
pub extend CausalConfidence with Eq::{not_equal, equal}

///|
pub extend ProcessEvent with @moonbitlang/core/debug.Debug::{to_repr}

///|
pub extend ProcessEvent with Eq::{not_equal, equal}

///|
pub extend CausalLink with @moonbitlang/core/debug.Debug::{to_repr}

///|
pub extend CausalLink with Eq::{not_equal, equal}

///|
pub extend CausalReport with @moonbitlang/core/debug.Debug::{to_repr}

///|
pub extend CausalReport with Eq::{not_equal, equal}
