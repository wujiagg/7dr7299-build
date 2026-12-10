const assert = require('node:assert/strict');
const fs = require('node:fs');
const { test } = require('node:test');

const source = fs.readFileSync(process.argv[2], 'utf8');
const helpers = source.slice(source.indexOf('const HNAT_HOOK_TOGGLE'), source.indexOf('function lua_truthy'));

function fixture(options = {}) {
	const events = [];
	let enabled = options.enabled ?? true;
	const whnatWrites = [];
	const netdevs = options.netdevs ?? ['eth0', 'ra0', 'rai0'];
	const netFlags = options.netFlags ?? { eth0: '0x1003', ra0: '0x1002', rai0: '0x1003' };
	const filesystem = {
		mkdir() {},
		open(path, mode) {
			let value;
			return {
				read() { return enabled ? 'enabled\n' : 'disabled\n'; },
				write(next) { value = next; return value.length; },
				flush() {
					if ((options.failDisable && value === '0\n') || (options.failRestore && value === '1\n'))
						return null;
					if (path.endsWith('hook_toggle')) {
						enabled = value === '1\n';
						events.push(enabled ? 'enabled' : 'disabled');
					} else if (path.endsWith('whnat_interface')) {
						whnatWrites.push(value.trim());
					}
					return true;
				},
				lock(kind) { return kind !== 'x' || !options.failLock; },
				close() {
					if (path.endsWith('.lock')) events.push('unlocked');
					return true;
				}
			};
		}
	};
	const utils = {
		exists: () => true,
		syslog() {},
		list_netdevs: () => netdevs,
		read_sysfs_net: (vif, attr) => (attr === 'flags' ? netFlags[vif] ?? null : null),
		exec(argv) {
			events.push(argv[0]);
			return argv[0].endsWith('mtk-qos') && options.failQos ? 1 : 0;
		}
	};
	const run = new Function('fs', 'utils', 'getenv', 'trim', 'length', 'sleep', 'die', 'require', 'type', 'match', 'int', 'hex',
		helpers + '\nreturn run_with_hwifi_hnat_quiesce;')(
		filesystem, utils, () => null, s => s.trim(), s => s.length, () => {}, err => { throw new Error(err); },
		() => ({ cursor: () => ({ get: () => null }) }), v => (typeof v === 'boolean' ? 'bool' : typeof v),
		(s, re) => re.exec(s), v => Number.parseInt(v, 10), v => Number.parseInt(v, 16));
	return { run, events, whnatWrites, enabled: () => enabled };
}

test('failed buffered HNAT write blocks the wireless change', () => {
	const { run, events, enabled } = fixture({ failDisable: true });
	assert.throws(() => run(() => events.push('changed')), /cannot disable HNAT/);
	assert(!events.includes('changed'));
	assert(events.includes('unlocked'));
	assert(enabled());
});

test('failure to acquire the lock blocks the wireless change', () => {
	const { run, events } = fixture({ failLock: true });
	assert.throws(() => run(() => events.push('changed')), /cannot acquire HNAT lock/);
	assert.deepEqual(events, ['unlocked']);
});

test('restore failures are reported and release the lock', () => {
	const { run, events } = fixture({ failRestore: true });
	assert.throws(() => run(() => events.push('changed')), /cannot restore HNAT hook/);
	assert.deepEqual(events, ['disabled', 'changed', 'unlocked']);
});

test('restores even when the wireless operation fails', () => {
	const { run, events, enabled } = fixture();
	assert.throws(() => run(() => { throw new Error('radio failure'); }), /radio failure/);
	assert.deepEqual(events, ['disabled', 'enabled', 'unlocked', '/usr/sbin/mtk-qos', '/sbin/smp.sh']);
	assert(enabled());
});

test('reports QoS failure after releasing the lock and attempts IRQ restore', () => {
	const { run, events } = fixture({ failQos: true });
	assert.throws(() => run(() => {}), /failed to reapply QoS/);
	assert.deepEqual(events, ['disabled', 'enabled', 'unlocked', '/usr/sbin/mtk-qos', '/sbin/smp.sh']);
});

test('a previously disabled HNAT hook stays disabled', () => {
	const { run, events, enabled } = fixture({ enabled: false });
	run(() => events.push('changed'));
	assert.deepEqual(events, ['changed', 'unlocked']);
	assert(!enabled());
});

test('restore re-registers UP wireless interfaces into whnat_interface', () => {
	const { run, whnatWrites } = fixture({
		netdevs: ['eth0', 'ra0', 'rai0', 'rax0', 'apcli0', 'apclii0'],
		netFlags: { eth0: '0x1003', ra0: '0x1002', rai0: '0x1303', rax0: '1', apcli0: '0', apclii0: null }
	});
	run(() => {});
	assert.deepEqual(whnatWrites, ['rai0 1', 'rax0 1']);
});

test('wireless credentials are not dumped to a diagnostic file', () => {
	assert(!source.includes('utils.log2file('));
});

test('no top-level function calls a later-declared function (ucode has no hoisting)', () => {
	const lines = source.split(/\r?\n/);
	const declLine = new Map();
	for (let i = 0; i < lines.length; i++) {
		const m = /^function\s+([A-Za-z_]\w*)\s*\(/.exec(lines[i]);
		if (m) declLine.set(m[1], i + 1);
	}
	assert(declLine.size > 0, 'expected top-level function declarations');

	const violations = [];
	let currentFn = null;
	let currentDecl = 0;
	for (let i = 0; i < lines.length; i++) {
		const line = lines[i];
		const m = /^function\s+([A-Za-z_]\w*)\s*\(/.exec(line);
		if (m) {
			currentFn = m[1];
			currentDecl = i + 1;
			continue;
		}
		if (!currentFn) continue;
		const code = line.replace(/\/\/.*$/, '').replace(/"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'/g, '');
		for (const call of code.matchAll(/(?<![.\w])([A-Za-z_]\w*)\s*\(/g)) {
			const callee = call[1];
			const calleeLine = declLine.get(callee);
			if (calleeLine && calleeLine > currentDecl) {
				violations.push(`${currentFn}() at line ${i + 1} calls ${callee}() declared later at line ${calleeLine}`);
			}
		}
	}
	assert.deepEqual(violations, []);
});
