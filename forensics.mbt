///|
/// Exclusion-based confidence levels from multi-snapshot temporal analysis.
///
/// **Key design**: We never assert positive causality. Coarse-grained snapshots
/// cannot resolve sub-interval event ordering. Instead we report which causal
/// hypotheses can be *excluded* and which remain *plausible*.
#derive(Debug, Eq)
pub(all) enum CausalConfidence {
  /// Parent and child both failed within the same inter-snapshot window.
  SameWindow
  /// Parent failed earlier, child later across observable snapshot
  /// boundaries. Consistent with cascade but also consistent with
  /// independent failure and timing coincidence.
  PlausibleCascade
  /// Cascade excluded by temporal evidence: child failed while parent
  /// was healthy throughout, or child failed before parent.
  Excluded
}

///|
#derive(Debug, Eq)
pub(all) struct ProcessEvent {
  identity : ProcessIdentity
  pid : Int32
  name : String
  ppid : Int32
  from_state : ProcessState
  to_state : ProcessState
  first_failure_at : Int32
  exited : Bool
  became_zombie : Bool
}

///|
#derive(Debug, Eq)
pub(all) struct CausalLink {
  parent : ProcessEvent
  child : ProcessEvent
  confidence : CausalConfidence
}

///|
#derive(Debug, Eq)
pub(all) struct CausalReport {
  snapshots : Array[String]
  links : Array[CausalLink]
  /// Processes whose parent never failed, and which have no parent at all.
  isolated : Array[ProcessEvent]
}

///|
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
/// Returns the index of the first snapshot where `identity` appears, or -1.
fn first_appearance(
  snapshots : Array[ProcFSSnapshot],
  identity : ProcessIdentity,
) -> Int32 {
  for si = 0; si < snapshots.length(); si = si + 1 {
    match find_by_identity(snapshots[si], identity) {
      Some(_) => return si
      None => ()
    }
  }
  -1
}

///|
/// Returns the first snapshot index where `identity` satisfies `predicate`, or -1.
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
/// Returns the index of the first snapshot *after birth* where `identity`
/// is absent (process exited), or -1 if present throughout its lifetime.
///
/// Crucially: absence at indices *before* the process first appears is NOT
/// an exit — it is pre-birth. Only absences after `first_appearance`
/// count as genuine process exit.
fn first_absent_after_birth(
  snapshots : Array[ProcFSSnapshot],
  identity : ProcessIdentity,
  birth : Int32,
) -> Int32 {
  if birth < 0 {
    // Never appeared — not meaningful to check absence
    return -1
  }
  for si = birth + 1; si < snapshots.length(); si = si + 1 {
    match find_by_identity(snapshots[si], identity) {
      Some(_) => ()
      None => return si
    }
  }
  -1
}

///|
/// Returns the earliest failure indicator, or -1 if neither exit nor terminal.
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
fn is_terminal(p : Process) -> Bool {
  p.state == Zombie || p.state == Dead
}

///|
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
/// **Bug fixes in this version:**
/// 1. `first_absent_after_birth` — absence before first appearance is
///    pre-birth, not exit. Eliminates false "exited at t=0" for newborn
///    processes.
/// 2. Phase 2 now generates Excluded CausalLinks when parent is healthy
///    and child failed — fixing the "healthy parent + dead child = Excluded"
///    case. Only truly parentless failures go to `isolated`.
///
/// **Exclusion logic (never positive causality):**
/// - SameWindow: both fail in same inter-snapshot interval.
/// - PlausibleCascade: parent observed failing earlier, child later.
///   Consistent with cascade, also consistent with independent events.
/// - Excluded: child failed, parent healthy; or child failed before parent.
pub fn backtrack_timeseries(snapshots : Array[ProcFSSnapshot]) -> CausalReport {
  let n = snapshots.length()
  let links : Array[CausalLink] = []
  let seen_pair : Array[(ProcessIdentity, ProcessIdentity)] = []
  let accounted_ids : Array[ProcessIdentity] = []

  // Phase 1: examine every parent-child pair observable in any snapshot
  for si = 0; si < n; si = si + 1 {
    let snap = snapshots[si]
    for pi = 0; pi < snap.processes.length(); pi = pi + 1 {
      let parent = snap.processes[pi]
      let kids = find_children(snap, parent.identity())
      for ki = 0; ki < kids.length(); ki = ki + 1 {
        let child_id = kids[ki]
        let pair_key = (parent.identity(), child_id)
        let mut already = false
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

        // Establish birth windows
        let parent_birth = first_appearance(snapshots, parent.identity())
        let child_birth = first_appearance(snapshots, child_id)

        // Find failure times (terminal or exit AFTER birth)
        let parent_term = first_snapshot_where(
          snapshots,
          parent.identity(),
          is_terminal,
        )
        let parent_exit = first_absent_after_birth(
          snapshots,
          parent.identity(),
          parent_birth,
        )
        let parent_fail_t = fail_time(parent_term, parent_exit)

        let child_term = first_snapshot_where(snapshots, child_id, is_terminal)
        let child_exit = first_absent_after_birth(
          snapshots, child_id, child_birth,
        )
        let child_fail_t = fail_time(child_term, child_exit)

        // Determine confidence
        let confidence = if child_fail_t < 0 && parent_fail_t < 0 {
          // Neither failed — skip entirely
          continue
        } else if child_fail_t >= 0 && parent_fail_t < 0 {
          // Child failed, parent healthy → cascade EXCLUDED
          Excluded
        } else if child_fail_t < 0 && parent_fail_t >= 0 {
          // Parent failed, child fine → not a cascade pair, skip
          continue
        } else if child_fail_t == parent_fail_t {
          SameWindow
        } else if child_fail_t > parent_fail_t {
          PlausibleCascade
        } else {
          // child_fail_t < parent_fail_t: child failed before parent
          Excluded
        }

        let p_evt = build_evt(parent.identity(), snapshots, parent_fail_t)
        let c_evt = build_evt(child_id, snapshots, child_fail_t)
        links.push({ parent: p_evt, child: c_evt, confidence, })

        accounted_ids.push(parent.identity())
        accounted_ids.push(child_id)
      }
    }
  }

  // Phase 2: truly isolated — failed processes with NO parent at all
  let isolated : Array[ProcessEvent] = []
  for si = 0; si < n; si = si + 1 {
    let snap = snapshots[si]
    for pi = 0; pi < snap.processes.length(); pi = pi + 1 {
      let p = snap.processes[pi]
      let birth = first_appearance(snapshots, p.identity())
      let p_term = first_snapshot_where(snapshots, p.identity(), is_terminal)
      let p_exit = first_absent_after_birth(snapshots, p.identity(), birth)
      let fail_t = fail_time(p_term, p_exit)
      if fail_t < 0 {
        continue
      }
      // Check if already accounted in a link
      let mut in_link = false
      for ai = 0; ai < accounted_ids.length(); ai = ai + 1 {
        if accounted_ids[ai].same_instance(p.identity()) {
          in_link = true
        }
      }
      if in_link {
        continue
      }
      // Check if it has ANY parent in this snapshot
      let parent_id = find_parent(snap, p.identity())
      match parent_id {
        Some(pid) => {
          // Has a parent. Check if parent is in the accounted list
          // (i.e., parent is in a link somewhere). If the parent was
          // never seen in any link, and the child failed, the parent
          // might be genuinely absent from all snapshots.
          // For now: if parent has no failure, this is an Excluded case
          // already handled in Phase 1. If parent IS in a link, child
          // is already accounted. Only truly orphan children (parent
          // never appears in any snapshot) go to isolated.
          let parent_birth = first_appearance(snapshots, pid)
          if parent_birth < 0 {
            // Parent never even existed in our data — truly orphan
            isolated.push(build_evt(p.identity(), snapshots, fail_t))
          }
          // If parent exists but was healthy, Phase 1 already made Excluded link
        }
        None => isolated.push(build_evt(p.identity(), snapshots, fail_t))
      }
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

  if fail_time >= 0 && fail_time < snapshots.length() {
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
    if !found && fail_time > 0 {
      exited = true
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

  if !exited && fail_time > 0 && fail_time < snapshots.length() {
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
    lines.push("  ISOLATED (no parent in snapshots):")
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
