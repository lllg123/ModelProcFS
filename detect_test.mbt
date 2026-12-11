///|
test "valid transitions within live states" {
  assert_eq(
    @modelprocfs.validate_transition(
      @modelprocfs.ProcessState::Running,
      @modelprocfs.ProcessState::Sleeping,
    ),
    @modelprocfs.StateTransition::Valid,
  )
  assert_eq(
    @modelprocfs.validate_transition(
      @modelprocfs.ProcessState::Sleeping,
      @modelprocfs.ProcessState::Running,
    ),
    @modelprocfs.StateTransition::Valid,
  )
}

///|
test "zombie cannot transition back to live state" {
  match
    @modelprocfs.validate_transition(
      @modelprocfs.ProcessState::Zombie,
      @modelprocfs.ProcessState::Running,
    ) {
    @modelprocfs.StateTransition::Invalid(_) => ()
    _ => abort("expected Invalid")
  }
}

///|
test "zombie to dead is valid" {
  assert_eq(
    @modelprocfs.validate_transition(
      @modelprocfs.ProcessState::Zombie,
      @modelprocfs.ProcessState::Dead,
    ),
    @modelprocfs.StateTransition::Valid,
  )
}

///|
test "dead cannot be revived" {
  match
    @modelprocfs.validate_transition(
      @modelprocfs.ProcessState::Dead,
      @modelprocfs.ProcessState::Running,
    ) {
    @modelprocfs.StateTransition::Invalid(_) => ()
    _ => abort("expected Invalid")
  }
}

///|
test "idle to suspect state is flagged" {
  match
    @modelprocfs.validate_transition(
      @modelprocfs.ProcessState::Idle,
      @modelprocfs.ProcessState::Zombie,
    ) {
    @modelprocfs.StateTransition::Invalid(_) => ()
    _ => abort("expected Invalid")
  }
}

///|
test "detect_state_violations catches illegal transitions" {
  let tree = @modelprocfs.ProcTree::new()
  tree.add_process(
    @modelprocfs.Process::new(
      pid=1,
      ppid=0,
      name="worker",
      state=@modelprocfs.ProcessState::Zombie,
      threads=1,
      vm_size_kb=100,
      vm_rss_kb=100,
      start_time_ticks=Some(1000L),
    ),
  )
  let before = @modelprocfs.ProcFSSnapshot::new(captured_at="T1", tree)
  tree.remove_process(1)
  tree.add_process(
    @modelprocfs.Process::new(
      pid=1,
      ppid=0,
      name="worker",
      state=@modelprocfs.ProcessState::Running,
      threads=1,
      vm_size_kb=100,
      vm_rss_kb=100,
      start_time_ticks=Some(1000L),
    ),
  )
  let after = @modelprocfs.ProcFSSnapshot::new(captured_at="T2", tree)
  let diff = @modelprocfs.diff_snapshots(before, after)
  let violations = @modelprocfs.detect_state_violations(diff)
  assert_true(violations.length() > 0)
  for v in violations {
    assert_eq(v.pid, 1)
  }
}

///|
test "detect_monotonic_leak requires 3+ points" {
  assert_eq(@modelprocfs.detect_monotonic_leak([4096, 8192]), None)
}

///|
test "detect_monotonic_leak finds monotonic growth" {
  let result = @modelprocfs.detect_monotonic_leak(
    [4096, 8192, 12288, 16384],
    min_growth_kb=4000,
  ).unwrap()
  assert_eq(result.net_growth_kb, 12288)
  assert_true(result.monotonic)
}

///|
test "detect_monotonic_leak rejects non-monotonic" {
  assert_eq(@modelprocfs.detect_monotonic_leak([4096, 12288, 8192]), None)
}

///|
test "detect_monotonic_leak rejects insufficient growth" {
  assert_eq(
    @modelprocfs.detect_monotonic_leak([4096, 4096, 4096], min_growth_kb=100),
    None,
  )
}

///|
test "detect_zombie_timeout finds long zombie streaks" {
  let tree = @modelprocfs.ProcTree::new()
  tree.add_process(
    @modelprocfs.Process::new(
      pid=99,
      ppid=1,
      name="defunct",
      state=@modelprocfs.ProcessState::Zombie,
      threads=0,
      vm_size_kb=100,
      vm_rss_kb=0,
      start_time_ticks=Some(500L),
    ),
  )
  let s1 = @modelprocfs.ProcFSSnapshot::new(captured_at="T1", tree)
  let s2 = @modelprocfs.ProcFSSnapshot::new(captured_at="T2", tree)
  let s3 = @modelprocfs.ProcFSSnapshot::new(captured_at="T3", tree)
  let results = @modelprocfs.detect_zombie_timeout(
    [s1, s2, s3],
    min_snapshots=3,
  )
  assert_eq(results.length(), 1)
  assert_eq(results[0].consecutive_snapshots, 3)
  assert_eq(results[0].first_seen_at, "T1")
  assert_eq(results[0].last_seen_at, "T3")
}
