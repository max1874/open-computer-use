// CI-only regression guards for the native execution boundary.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
const read = (path) => readFile(new URL(`../${path}`, import.meta.url), 'utf8');
const source = await read('Sources/Bridge/Bridge.swift');

test('the native bridge has no activation, cursor delivery or screenshot escape hatch', () => {
  for (const forbidden of [/\.activate\s*\(/, /cghidEventTap/, /mouseEventSource/,
                           /case "activate"/, /case "capture"/, /case "DRAG"/, /case "INCREMENT"/, /case "DECREMENT"/, /CGPreflightScreenCaptureAccess/]) {
    assert.doesNotMatch(source, forbidden);
  }
  assert.match(source, /event\.postToPid\(pid\)/);
  assert.match(source, /unsupported background operation/);
});

test('the background bridge cannot reach the visual fallback or the simulator', async () => {
  const manifest = await read('Package.swift');
  assert.match(manifest, /\.target\(name: "Bridge", dependencies: \["Core"\]\)/);
  assert.match(manifest, /\.target\(name: "Core"\)/);
  for (const path of ['Sources/Bridge/Bridge.swift', 'Sources/Core/Table.swift', 'Sources/Core/Outcome.swift']) {
    const text = await read(path);
    assert.doesNotMatch(text, /^import (Pointer|Simulator)$/m, path);
    assert.doesNotMatch(text, /"axe"/, path);
  }
});

test('the simulator route runs only listed AXe commands on one resolved simulator', async () => {
  const simulator = await read('Sources/Simulator/Simulator.swift');
  const listed = simulator.slice(simulator.indexOf('package let passthrough = ['), simulator.indexOf('package func simulator('));
  for (const outside of ['agent', 'remote', 'init', 'serve', 'shutdown', 'list-devices', 'device-port']) {
    assert.doesNotMatch(listed, new RegExp(`"${outside}"`), outside);
  }
  const refusal = simulator.indexOf('guard (["observe", "act"] + passthrough).contains(command) else {');
  assert.ok(refusal >= 0 && refusal < simulator.indexOf('try lease('));
  assert.equal(simulator.match(/\["axe"\]/g).length, 1);
  assert.match(simulator, /guard !rest\.contains\("--udid"\)/);
  const calls = simulator.match(/try run\(\[[\s\S]*?capture:/g);
  assert.equal(calls.length, 6);
  for (const call of calls) assert.match(call, /"--udid", udid/, call);
});

test('a simulated touch lands only on the element it was chosen for', async () => {
  const simulator = await read('Sources/Simulator/Simulator.swift');
  const act = simulator.slice(simulator.indexOf('func act('), simulator.indexOf('func settled('));
  const touch = act.indexOf('deliver(udid, at: point');
  for (const guard of ['screen.fingerprint.hasPrefix(positional[0])', 'try resolve(screen.table, choice)',
                       'landing.pid == screen.pid', 'lands(landing, on: target, in: screen)',
                       'let typing = textOperations.contains(action.operation) ? text : nil']) {
    assert.ok(act.indexOf(guard) >= 0 && act.indexOf(guard) < touch, guard);
  }
  assert.match(act, /deliver\(udid, at: point, typing: typing\)/);
  // After the tap has gone out, nothing in deliver may report not_delivered.
  const deliver = simulator.slice(simulator.indexOf('func deliver('), simulator.indexOf('func frontmost('));
  const afterTap = deliver.slice(deliver.indexOf('guard tap.status == 0'));
  assert.doesNotMatch(afterTap, /return \.failure\(error\)/);
  const raised = afterTap.match(/BridgeError\(/g).length;
  assert.ok(raised >= 3);
  assert.equal((afterTap.match(/delivery: \.uncertain\)/g) || []).length, raised);
});

test('fallback input reaches only the shot window on top, then restores pointer and focus', async () => {
  const pointer = await read('Sources/Pointer/Pointer.swift');
  const deliver = pointer.slice(pointer.indexOf('func deliver('), pointer.indexOf('func post('));
  const input = deliver.indexOf('try input(points)');
  for (const guard of ['token(window) == shot', 'if !bringForward(', 'if keyboard, !hasKeyboard(app, window)']) {
    assert.ok(deliver.indexOf(guard) >= 0 && deliver.indexOf(guard) < input, guard);
  }
  assert.ok(input < deliver.indexOf('restore(previous, app: app, pointer: pointer)'));
  assert.equal(pointer.match(/cghidEventTap/g).length, 1);
  assert.equal(pointer.match(/emit\(try deliver\(/g).length + pointer.match(/emit\(try shot\(/g).length,
               pointer.match(/emit\(try /g).length);
});

test('only an unread identifier can stand in for a present one', () => {
  assert.match(source, /unreadIdentifier: unknown\.contains\(kAXIdentifierAttribute\)/);
  const walk = source.slice(source.indexOf('func walk('), source.indexOf('// Offscreen and zero-size'));
  assert.match(walk, /identity\.identifier\.isEmpty && attributeCache\?\[element\]\?\.unreadIdentifier == true/);
  assert.match(walk, /if identifierUnread \{\s*unreadIDs/);
  const match = source.slice(source.indexOf('func couldMatch('), source.indexOf('func runningApp('));
  assert.match(match, /identity\.identifier\.isEmpty \|\| identity\.identifier == other\.identity\.identifier \|\| other\.identifierUnread/);
});

test('native row clicks cannot fall through to a physical pointer route', () => {
  const click = source.slice(source.indexOf('    case "CLICK":'), source.indexOf('    case "KEY_CHORD"'));
  assert.match(click, /guard let target = backgroundClickTarget/);
  assert.match(click, /throw BridgeError/);
  assert.match(click, /setAttribute\(target.element, target.attribute, target.value\)/);
});

test('all editing keys stay inside the native field-command whitelist', () => {
  const field = source.slice(source.indexOf('    case "KEY_CHORD":'), source.indexOf('    case "SELECT_TEXT":'));
  assert.match(field, /guard editingKeys.contains\(key\)/);
  assert.ok(field.indexOf('guard editingKeys') < field.indexOf('try focus('));
  assert.doesNotMatch(field, /cmd\+tab|cmd\+q/);
});

test('editing requires a window editor at publication and delivery', () => {
  const editor = source.slice(source.indexOf('func textEditor('), source.indexOf('let checkableRoles'));
  assert.match(editor, /filename\(of: element, role: role\)\.isEmpty/);
  assert.match(editor, /kAXWindowRole/);
  const operations = source.slice(source.indexOf('func operations('), source.indexOf('func backgroundClickTarget('));
  assert.match(operations, /if textEditor\(element, role: role, surface: surface\)/);
  const execute = source.slice(source.indexOf('func executeAction('), source.indexOf('    case "PRESS":'));
  assert.match(execute, /\["TYPE_TEXT", "PASTE_TEXT", "SELECT_TEXT", "KEY_CHORD"\]/);
  assert.match(execute, /!textEditor\(element, role: string\(element, kAXRoleAttribute\), surface: target.surface\)/);
  assert.match(execute, /throw BridgeError\(message: "target is not a supported window text editor"\)/);
});

test('scrolling uses a proven observed area and native vertical page controls', () => {
  const execute = source.slice(source.indexOf('func executeAction('));
  const scroll = execute.slice(execute.indexOf('    case "SCROLL_UP", "SCROLL_DOWN":'), execute.indexOf('    case "PRESS":'));
  assert.ok(execute.indexOf('try observedTarget(request, app: app)') < execute.indexOf('    case "SCROLL_UP", "SCROLL_DOWN":'));
  assert.match(scroll, /kAXScrollAreaRole/);
  assert.match(scroll, /scrollControls\(element\)/);
  assert.match(scroll, /perform\(button, kAXPressAction\)/);
  assert.doesNotMatch(source, /mainScrollArea|scrollWheelEvent/);
  const bar = source.slice(source.indexOf('func scrollControls('), source.indexOf('func operations('));
  assert.match(bar, /AXIncrementPage/);
  assert.match(bar, /AXDecrementPage/);
  assert.match(bar, /guard !secureField\(area\) else \{ return nil \}/);
  assert.ok(bar.indexOf('guard !secureField(area)') < bar.indexOf('children(area)'));
  assert.match(source, /if role == kAXScrollAreaRole, !secureField\(element\) \{/);
});
