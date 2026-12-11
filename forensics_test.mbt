///|
test "confirmed cascade: parent fails first, child next snapshot" {
  // T1: all Running
  // T2: parent Zombie, child still Running
  // T3: child also Zombie → parent failed first, confirmed cascade
  let tree = @modelprocfs.ProcTree::new()
  tree.add_process(
    @modelprocfs.Process::new(
      pid=10,
      ppid=0,
      name="broker",
      state=@modelprocfs.ProcessState::Running,
      threads=2,
      vm_size_kb=32768,
      vm_rss_kb=8192,
      start_time_ticks=Some(100L),
    ),
  )
  tree.add_process(
    @modelprocfs.Process::new(
      pid=11,
      ppid=10,
      name="handler",
      state=@modelprocfs.ProcessState::Running,
      threads=1,
      vm_size_kb=4096,
      vm_rss_kb=1024,
      start_time_ticks=Some(200L),
    ),
  )
  let s1 = @modelprocfs.ProcFSSnapshot::new(captured_at="T1", tree)
  // T2: parent zombie, child running
  tree.remove_process(10)
  tree.add_process(
    @modelprocfs.Process::new(
      pid=10,
      ppid=0,
      name="broker",
      state=@modelprocfs.ProcessState::Zombie,
      threads=0,
      vm_size_kb=32768,
      vm_rss_kb=0,
      start_time_ticks=Some(100L),
    ),
  )
  let s2 = @modelprocfs.ProcFSSnapshot::new(captured_at="T2", tree)
  // T3: child also zombie
  tree.remove_process(11)
  tree.add_process(
    @modelprocfs.Process::new(
      pid=11,
      ppid=10,
      name="handler",
      state=@modelprocfs.ProcessState::Zombie,
      threads=0,
      vm_size_kb=4096,
      vm_rss_kb=0,
      start_time_ticks=Some(200L),
    ),
  )
  let s3 = @modelprocfs.ProcFSSnapshot::new(captured_at="T3", tree)

  let report = @modelprocfs.backtrack_timeseries([s1, s2, s3])
  let mut saw_confirmed = false
  for i = 0; i < report.links.length(); i = i + 1 {
    if report.links[i].confidence ==
      @modelprocfs.CausalConfidence::PlausibleCascade {
      saw_confirmed = true
      assert_eq(report.links[i].parent.pid, 10)
      assert_eq(report.links[i].child.pid, 11)
    }
  }
  assert_true(saw_confirmed)
}

///|
test "same window: parent and child fail in same pairwise interval" {
  // T1: both Running
  // T2: both Zombie → same window, cannot distinguish from OOM kill
  let tree = @modelprocfs.ProcTree::new()
  tree.add_process(
    @modelprocfs.Process::new(
      pid=20,
      ppid=0,
      name="svc",
      state=@modelprocfs.ProcessState::Running,
      threads=1,
      vm_size_kb=100,
      vm_rss_kb=100,
      start_time_ticks=Some(300L),
    ),
  )
  tree.add_process(
    @modelprocfs.Process::new(
      pid=21,
      ppid=20,
      name="worker",
      state=@modelprocfs.ProcessState::Running,
      threads=1,
      vm_size_kb=100,
      vm_rss_kb=100,
      start_time_ticks=Some(400L),
    ),
  )
  let s1 = @modelprocfs.ProcFSSnapshot::new(captured_at="T1", tree)
  // T2: both zombie
  tree.remove_process(20)
  tree.remove_process(21)
  tree.add_process(
    @modelprocfs.Process::new(
      pid=20,
      ppid=0,
      name="svc",
      state=@modelprocfs.ProcessState::Zombie,
      threads=0,
      vm_size_kb=100,
      vm_rss_kb=0,
      start_time_ticks=Some(300L),
    ),
  )
  tree.add_process(
    @modelprocfs.Process::new(
      pid=21,
      ppid=20,
      name="worker",
      state=@modelprocfs.ProcessState::Zombie,
      threads=0,
      vm_size_kb=100,
      vm_rss_kb=0,
      start_time_ticks=Some(400L),
    ),
  )
  let s2 = @modelprocfs.ProcFSSnapshot::new(captured_at="T2", tree)

  let report = @modelprocfs.backtrack_timeseries([s1, s2])
  assert_eq(report.isolated.length(), 0)
  let mut saw_same = false
  for i = 0; i < report.links.length(); i = i + 1 {
    if report.links[i].confidence == @modelprocfs.CausalConfidence::SameWindow {
      saw_same = true
    }
  }
  assert_true(saw_same)
}

///|
test "excluded: child exits but parent stays healthy" {
  // T1: both Running. T2: child exited, parent still Running.
  // → child failed, parent healthy → cascade EXCLUDED
  let tree = @modelprocfs.ProcTree::new()
  tree.add_process(
    @modelprocfs.Process::new(
      pid=30,
      ppid=0,
      name="stable",
      state=@modelprocfs.ProcessState::Running,
      threads=1,
      vm_size_kb=100,
      vm_rss_kb=100,
      start_time_ticks=Some(500L),
    ),
  )
  tree.add_process(
    @modelprocfs.Process::new(
      pid=31,
      ppid=30,
      name="flake",
      state=@modelprocfs.ProcessState::Running,
      threads=1,
      vm_size_kb=100,
      vm_rss_kb=100,
      start_time_ticks=Some(600L),
    ),
  )
  let s1 = @modelprocfs.ProcFSSnapshot::new(captured_at="T1", tree)
  tree.remove_process(31)
  let s2 = @modelprocfs.ProcFSSnapshot::new(captured_at="T2", tree)

  let report = @modelprocfs.backtrack_timeseries([s1, s2])
  // Child failed (exited), parent healthy → Excluded link
  let mut saw_excluded = false
  for i = 0; i < report.links.length(); i = i + 1 {
    if report.links[i].confidence == @modelprocfs.CausalConfidence::Excluded &&
      report.links[i].child.pid == 31 {
      saw_excluded = true
    }
  }
  assert_true(saw_excluded)
}

///|
test "no failures produces empty report" {
  let tree = @modelprocfs.ProcTree::new()
  tree.add_process(
    @modelprocfs.Process::new(
      pid=1,
      ppid=0,
      name="init",
      state=@modelprocfs.ProcessState::Running,
      threads=1,
      vm_size_kb=4096,
      vm_rss_kb=1024,
    ),
  )
  let s1 = @modelprocfs.ProcFSSnapshot::new(captured_at="T1", tree)
  let s2 = @modelprocfs.ProcFSSnapshot::new(captured_at="T2", tree)
  let report = @modelprocfs.backtrack_timeseries([s1, s2])
  assert_eq(report.links.length(), 0)
  assert_eq(report.isolated.length(), 0)
}

///|
test "narrative groups by confidence" {
  let tree = @modelprocfs.ProcTree::new()
  tree.add_process(
    @modelprocfs.Process::new(
      pid=40,
      ppid=0,
      name="parent",
      state=@modelprocfs.ProcessState::Running,
      threads=1,
      vm_size_kb=100,
      vm_rss_kb=100,
      start_time_ticks=Some(700L),
    ),
  )
  tree.add_process(
    @modelprocfs.Process::new(
      pid=41,
      ppid=40,
      name="child",
      state=@modelprocfs.ProcessState::Running,
      threads=1,
      vm_size_kb=100,
      vm_rss_kb=100,
      start_time_ticks=Some(800L),
    ),
  )
  let s1 = @modelprocfs.ProcFSSnapshot::new(captured_at="T1", tree)
  // T2: parent zombies
  tree.remove_process(40)
  tree.add_process(
    @modelprocfs.Process::new(
      pid=40,
      ppid=0,
      name="parent",
      state=@modelprocfs.ProcessState::Zombie,
      threads=0,
      vm_size_kb=100,
      vm_rss_kb=0,
      start_time_ticks=Some(700L),
    ),
  )
  let s2 = @modelprocfs.ProcFSSnapshot::new(captured_at="T2", tree)
  // T3: child zombies
  tree.remove_process(41)
  tree.add_process(
    @modelprocfs.Process::new(
      pid=41,
      ppid=40,
      name="child",
      state=@modelprocfs.ProcessState::Zombie,
      threads=0,
      vm_size_kb=100,
      vm_rss_kb=0,
      start_time_ticks=Some(800L),
    ),
  )
  let s3 = @modelprocfs.ProcFSSnapshot::new(captured_at="T3", tree)
  let report = @modelprocfs.backtrack_timeseries([s1, s2, s3])
  let text = report.narrative()
  assert_true(text.contains("PLAUSIBLE CASCADE"))
}
