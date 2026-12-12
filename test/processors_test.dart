import 'package:hottest/src/processors.dart';
import 'package:test/test.dart';

void main() {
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

  test('free memory is MemAvailable of MemTotal, or the room left in the cgroup when less', () {
    const meminfo = 'MemTotal:       16000000 kB\nMemFree:         1000000 kB\nMemAvailable:    8000000 kB\n';
    expect(linuxFreeMemoryPercent(meminfo: meminfo), 50);
    expect(linuxFreeMemoryPercent(meminfo: meminfo, memoryMax: 'max\n', memoryCurrent: '123'), 50);
    expect(linuxFreeMemoryPercent(meminfo: meminfo, memoryMax: '4000000000', memoryCurrent: '3000000000'), 25);
    expect(linuxFreeMemoryPercent(), isNull);
  });
}
