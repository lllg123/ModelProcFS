///|
/// Exclusion-based confidence levels from multi-snapshot temporal analysis.
///
/// **Key design**: We never assert positive causality. Coarse-grained snapshots
/// cannot resolve sub-interval event ordering. Instead we report which causal
/// hypotheses can be *excluded* and which remain *plausible*.
#derive(Debug, Eq)
pub(all) enum CausalConfidence {
  /// Parent and child both failed within the same inter-snapshot window.
  /// Cascade indistinguishable from shared external cause (OOM killer,
  /// SIGKILL broadcast, cgroup freeze). Finer-grain sampling required.
  SameWindow
  /// Parent failed earlier, child later across observable snapshot
  /// boundaries. Cascade *cannot be ruled out* by available data, but
  /// also not confirmed: independent failure + timing coincidence
  /// cannot be excluded. Label: "plausible cascade, verify with logs".
  PlausibleCascade
  /// Child failed while parent remained healthy throughout all snapshots,
  /// or child failed before parent — cascade can be excluded.
  Excluded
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
/// Result of time-series exclusion analysis across ≥ 2 snapshots.
#derive(Debug, Eq)
pub(all) struct CausalReport {
  snapshots : Array[String]
  links : Array[CausalLink]
  /// Processes that failed with no failed ancestor in any snapshot.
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
/// Exclusion-based temporal analysis across ≥ 2 consecutive snapshots.
///
/// **Algorithm (exclusion logic, never positive causality):**
/// 1. Track each process across all snapshots. Record the snapshot index
///    where it first enters Zombie/Dead or first disappears.
/// 2. For each (parent, child) pair linked by ppid:
///    a. Both fail in same inter-snapshot interval → `SameWindow`.
///       Every competing hypothesis (cascade, OOM, independent) remains
///       live. No causal claim is made.
///    b. Parent fails at t_i, child at t_j where j > i →
///       `PlausibleCascade`. Temporal ordering is consistent with
///       cascade but also consistent with independent failure
///       (parent exits gracefully between T_{i-1} and T_i, child
///       crashes between T_{j-1} and T_j for unrelated reasons).
///       Recommend finer-grain sampling or log correlation.
///    c. Child failed while parent stayed healthy throughout, or
///       child failed before parent → `Excluded`. Cascade is
///       ruled out by temporal evidence.
/// 3. Processes with no failed ancestor are `isolated`.
///
/// **Input:** Array of snapshots in temporal order (≥ 2).
///
/// **Example (SameWindow):**
///   T1: parent(R) child(R)   T2: parent(Z) child(Z)
///   → both failed in [T1,T2) → SameWindow
///
/// **Example (PlausibleCascade):**
///   T1: parent(R) child(R)   T2: parent(Z) child(R)   T3: parent(Z) child(Z)
///   → parent failed in [T1,T2), child in [T2,T3) → PlausibleCascade
pub fn backtrack_timeseries(snapshots : Array[ProcFSSnapshot]) -> CausalReport {
  let n = snapshots.length()
  let links : Array[CausalLink] = []
  let seen_pair : Array[(ProcessIdentity, ProcessIdentity)] = []
  let accounted_ids : Array[ProcessIdentity] = []

  // Phase 1: For each snapshot, examine all parent-child pairs
  for si = 0; si < n; si = si + 1 {
    let snap = snapshots[si]
    for pi = 0; pi < snap.processes.length(); pi = pi + 1 {
      let parent = snap.processes[pi]
      let kids = find_children(snap, parent.identity())
      for ki = 0; ki < kids.length(); ki = ki + 1 {
        let child_id = kids[ki]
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

        let child_fail = first_snapshot_where(snapshots, child_id, is_terminal)
        let child_exit = first_absent_at(snapshots, child_id)
        let child_fail_time = fail_time(child_fail, child_exit)
        if child_fail_time < 0 {
          continue
        }

        // EXCLUSION LOGIC:
        let confidence = if child_fail_time == parent_fail_time {
          // Same window: cannot exclude any hypothesis
          SameWindow
        } else if child_fail_time > parent_fail_time {
          // Parent observed failing earlier. Consistent with cascade,
          // but also consistent with independent events separated
          // by sub-interval timing. Do NOT assert causality.
          PlausibleCascade
        } else {
          // child_fail_time < parent_fail_time
          // Child failed before parent: cascade EXCLUDED
          Excluded
        }

        let parent_event = build_evt(
          parent.identity(),
          snapshots,
          parent_fail_time,
        )
        let child_event = build_evt(child_id, snapshots, child_fail_time)
        links.push({ parent: parent_event, child: child_event, confidence, })

        accounted_ids.push(parent.identity())
        accounted_ids.push(child_id)
      }
    }
  }

  // Phase 2: Find isolated failures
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
            isolated.push(build_evt(p.identity(), snapshots, fail_t))
          }
        }
        None => isolated.push(build_evt(p.identity(), snapshots, fail_t))
      }
      accounted_ids.push(p.identity())
    }
  }

  let snap_names : Array[String] = []
  for si = 0; si < n; si = si + 1 {
    snap_names.push(snapshots[si].captured_at)
  }

  { snapshots: snap_names, links, isolated, }
}

///|
fn build_evt(
  identity : ProcessIdentity,
  snapshots : Array[ProcFSSnapshot],
  fail_time : Int32,
) -> ProcessEvent {
  let mut from_state = ProcessState::Running
  let mut to_state = ProcessState::Dead
  let mut exited = false
  let mut became_zombie = false
  let mut name = "?"
  let mut ppid = 0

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
      exited = true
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

  let plausible : Array[CausalLink] = []
  let same_win : Array[CausalLink] = []
  let excl : Array[CausalLink] = []
  for i = 0; i < self.links.length(); i = i + 1 {
    match self.links[i].confidence {
      PlausibleCascade => plausible.push(self.links[i])
      SameWindow => same_win.push(self.links[i])
      Excluded => excl.push(self.links[i])
    }
  }

  if plausible.length() > 0 {
    lines.push(
      "  PLAUSIBLE CASCADE (consistent with cascade; cannot exclude independent failure):",
    )
    for i = 0; i < plausible.length(); i = i + 1 {
      let l = plausible[i]
      lines.push(
        "    pid \{l.parent.pid}(\{l.parent.name}) \{l.parent.from_state.label()}→\{l.parent.to_state.label()} @t=\{l.parent.first_failure_at}",
      )
      lines.push(
        "      → pid \{l.child.pid}(\{l.child.name}) \{l.child.from_state.label()}→\{l.child.to_state.label()} @t=\{l.child.first_failure_at}",
      )
    }
  }

  if same_win.length() > 0 {
    lines.push(
      "  SAME-WINDOW (cascade indistinguishable from shared external cause):",
    )
    for i = 0; i < same_win.length(); i = i + 1 {
      let l = same_win[i]
      lines.push(
        "    pid \{l.parent.pid}(\{l.parent.name}) and \{l.child.pid}(\{l.child.name}) both failed @t=\{l.parent.first_failure_at}",
      )
    }
  }

  if excl.length() > 0 {
    lines.push("  EXCLUDED (cascade ruled out by temporal evidence):")
    for i = 0; i < excl.length(); i = i + 1 {
      let l = excl[i]
      lines.push(
        "    pid \{l.parent.pid}(\{l.parent.name}) @t=\{l.parent.first_failure_at}, pid \{l.child.pid}(\{l.child.name}) @t=\{l.child.first_failure_at}",
      )
    }
  }

  if self.isolated.length() > 0 {
    lines.push("  ISOLATED (no failed ancestor):")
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
