import 'package:hottest/src/processors.dart';
import 'package:test/test.dart';

void main() {
  int usableProcessors({required int online, String? status, String? cpuMax}) {
    return resolveLinuxCpuLimits(
      online: online,
      status: status,
      procSelfCgroup: null,
      readCpuMax: (_) => cpuMax,
    ).processors;
  }

  test('nested CPU quotas use the tightest budget and include siblings on ties', () {
    for (final child in ['200000 100000', '800000 100000', 'max 100000', '100000 100000']) {
      final limits = resolveLinuxCpuLimits(
        online: 8,
        status: null,
        procSelfCgroup: '0::/parent/child',
        readCpuMax: (dir) => dir.endsWith('/parent')
            ? '100000 50000'
            : dir.endsWith('/child')
            ? child
            : null,
      );
      final tighter = child == '100000 100000';
      expect(limits.processors, tighter ? 1 : 2);
      expect(limits.quotaDir, tighter ? '/sys/fs/cgroup/parent/child' : '/sys/fs/cgroup/parent');
    }
  });

  test('all online processors without limits', () {
    expect(usableProcessors(online: 18), 18);
  });

  test('the processors the affinity allows', () {
    expect(usableProcessors(online: 18, status: 'Name:\tdart\nCpus_allowed_list:\t0-3,8,10-11\n'), 7);
  });

  test('the cgroup quota, rounded up', () {
    expect(usableProcessors(online: 18, cpuMax: '800000 100000\n'), 8);
    expect(usableProcessors(online: 18, cpuMax: '150000 100000\n'), 2);
  });

  test('no quota', () {
    expect(usableProcessors(online: 18, cpuMax: 'max 100000\n'), 18);
  });

  test('the fewest of all limits', () {
    expect(usableProcessors(online: 18, status: 'Cpus_allowed_list:\t0-7\n', cpuMax: '400000 100000'), 4);
  });
}
