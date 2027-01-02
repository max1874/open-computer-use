// CI-only regression guards for the native execution boundary.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readdir, readFile } from 'node:fs/promises';
const read = (path) => readFile(new URL(`../${path}`, import.meta.url), 'utf8');
const source = await read('Sources/Bridge/Bridge.swift');
const bridgeFiles = (await readdir(new URL('../Sources/Bridge', import.meta.url))).map((name) => `Sources/Bridge/${name}`);
const bridge = (await Promise.all(bridgeFiles.map(read))).join('\n');

test('the native bridge has no activation, cursor delivery or screenshot escape hatch', () => {
  for (const forbidden of [/cghidEventTap/, /mouseEventSource/,
                           /case "activate"/, /case "capture"/, /case "DRAG"/, /case "INCREMENT"/, /case "DECREMENT"/, /CGPreflightScreenCaptureAccess/]) {
    assert.doesNotMatch(bridge, forbidden);
  }
  assert.match(source, /event\.postToPid\(pid\)/);
  assert.match(source, /unsupported background operation/);
});

test('the bridge activates only the app the user was in, after the target took the front', async () => {
  const guard = await read('Sources/Bridge/FocusGuard.swift');
  assert.equal(bridge.match(/\.activate\s*\(/g).length, 1);
  assert.match(guard, /if app\.processIdentifier != target \{ user = app\.processIdentifier \} else if let user \{ handBack\(to: user\) \}/);
  assert.match(guard, /guard !userSwitched\(\), [^\n]*== target else \{ return \}\s+handedBack = NSRunningApplication\(processIdentifier: user\)\?\.activate\(\)/);
});

test('the background bridge cannot reach the visual fallback, simulator or physical device', async () => {
  const manifest = await read('Package.swift');
  assert.match(manifest, /\.target\(name: "Bridge", dependencies: \["Core"\]\)/);
  assert.match(manifest, /\.target\(name: "Core"\)/);
  for (const path of [...bridgeFiles, 'Sources/Core/Table.swift', 'Sources/Core/Outcome.swift']) {
    const text = await read(path);
    assert.doesNotMatch(text, /^import (Pointer|Simulator|Device)$/m, path);
    assert.doesNotMatch(text, /"axe"/, path);
  }
});

test('the physical device route runs only listed commands and stays off the Mac pointer and focus', async () => {
  const device = await read('Sources/Device/Device.swift');
  const helper = await read('device-helper/src/main.rs');
  const start = device.indexOf('package let deviceCommands = [');
  const listed = device.slice(start, device.indexOf('package struct PhysicalDevice'));
  assert.ok(start >= 0 && listed.length > 0);
  for (const outside of ['agent', 'remote', 'init', 'serve', 'boot', 'shutdown', 'erase']) {
    assert.doesNotMatch(listed, new RegExp(`"${outside}"`), outside);
  }
  const refusal = device.indexOf('guard deviceCommands.contains(command) else {');
  assert.ok(refusal >= 0 && refusal < device.indexOf('try deviceLease('));
  assert.match(device, /guard !rest\.contains\("--udid"\)/);
  for (const forbidden of [/cghidEventTap/, /mouseEventSource/, /\.activate\s*\(/]) {
    assert.doesNotMatch(device, forbidden);
  }
  for (const forbidden of [/CGEvent/, /cghidEventTap/, /NSWorkspace/, /AppKit/, /CoreGraphics/]) {
    assert.doesNotMatch(helper, forbidden);
  }
  assert.match(helper, /stop_media_stream/);
  assert.match(helper, /remove_main_keyboard/);
  assert.match(helper, /libc::flock/);
});

test('the simulator route runs only listed commands on one resolved simulator', async () => {
  const simulator = await read('Sources/Simulator/Simulator.swift');
  const commands = await read('Sources/Simulator/Commands.swift');
  const device = await read('Sources/Simulator/Device.swift');
  const start = commands.indexOf('package let commands = [');
  const listed = commands.slice(start, commands.indexOf('func run('));
  assert.ok(start >= 0 && listed.length > 0);
  for (const outside of ['agent', 'remote', 'init', 'serve', 'boot', 'shutdown', 'erase', 'list-devices', 'device-port']) {
    assert.doesNotMatch(listed, new RegExp(`"${outside}"`), outside);
  }
  const refusal = simulator.indexOf('guard (["observe", "act"] + commands).contains(command) else {');
  assert.ok(refusal >= 0 && refusal < simulator.indexOf('try lease('));
  assert.match(simulator, /guard !rest\.contains\("--udid"\)/);
  // The only program it starts is Xcode's, to take a picture of that simulator.
  const calls = [simulator, commands, device].flatMap((text) => text.match(/try process\(.*/g) || []);
  assert.equal(calls.length, 1);
  assert.match(calls[0], /"\/usr\/bin\/xcrun", \["simctl", "io", udid, "screenshot"/);
});

test('a simulated touch lands only on the element it was chosen for', async () => {
  const simulator = await read('Sources/Simulator/Simulator.swift');
  const act = simulator.slice(simulator.indexOf('func act('), simulator.indexOf('func settled('));
  const touch = act.indexOf('deliver(device, to: node, on: display, typing: typing)');
  for (const guard of ['screen.fingerprint.hasPrefix(positional[0])', 'try resolve(screen.table, choice)',
                       'let display = try device.screen().active', 'try hit(device, node.centre)', 'landing.pid == screen.pid', 'lands(landing, on: target, in: screen)',
                       'let typing = textOperations.contains(action.operation) ? text : nil']) {
    assert.ok(act.indexOf(guard) >= 0 && act.indexOf(guard) < touch, guard);
  }
  // The text is checked before the tap, and the tap goes to the point that was checked.
  const deliver = simulator.slice(simulator.indexOf('func deliver('), simulator.indexOf('func frontmost('));
  const checked = deliver.indexOf('text.map(typing)');
  assert.ok(checked >= 0 && checked < deliver.indexOf('.play(steps, on: display)'));
  assert.deepEqual(deliver.match(/\.touch\(\[[^\]]*\]/g), ['.touch([node.centre]', '.touch([node.centre]']);
  // Once a step has gone out, nothing may report not_delivered.
  const device = await read('Sources/Simulator/Device.swift');
  const play = device.slice(device.indexOf('func play('), device.indexOf('private var held'));
  const failed = play.slice(play.indexOf('} catch {'));
  const raised = failed.match(/BridgeError\(/g).length;
  assert.equal(raised, 1);
  assert.equal((failed.match(/delivery: \.uncertain\)/g) || []).length, raised);
  assert.ok(play.indexOf('now.rotation == display.rotation') < play.indexOf('try send('));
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
  assert.match(source, /node\.unreadIdentifier = unknown\.contains\(kAXIdentifierAttribute\)/);
  const walk = source.slice(source.indexOf('func walk('), source.indexOf('// Offscreen and zero-size'));
  assert.match(walk, /if identity\.identifier\.isEmpty, metadata\(element\)\.unreadIdentifier \{\s*unreadIDs/);
});

test('observing and acting read a control through one rule', async () => {
  // A SwiftUI toolbar button has no readable subrole. The table offered it and a second
  // reader in the executor then refused it, on every press (2026-12-21).
  assert.equal(source.match(/AXUIElementCopyMultipleAttributeValues\(/g).length, 1);
  assert.equal(source.match(/AXUIElementCopyAttributeValue\(element, /g).length, 1);
  assert.match(source, /optionalMetadata: Set<String> = \[[^\]]*kAXSubroleAttribute/);
  const act = source.slice(source.indexOf('func execute('), source.indexOf('// MARK: - Entry points'));
  assert.doesNotMatch(act, /snapshot\(/);
  // Only proven elements reach the executor, and the census ends where input starts.
  assert.match(source, /targets: Dictionary\(uniqueKeysWithValues: snap\.elements\.filter\(\\\.identityProven\)/);
  assert.match(act, /action\.path\.flatMap\(\{ page\.targets\[\$0\] \}\)/);
  const start = source.slice(source.indexOf('func startInput('), source.indexOf('func post('));
  const checked = start.indexOf('try requireProcess()');
  assert.ok(checked >= 0 && checked < start.indexOf('census = nil'));
  // No other act can run between that census and its input.
  const command = await read('Sources/open-computer-use/main.swift');
  const main = command.slice(command.indexOf('func act('), command.indexOf('func main('));
  const held = main.indexOf('try holdInput()');
  assert.ok(held >= 0 && held < main.indexOf('try observe(app)'));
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

test('menu keys never beep in a native field of a background app', () => {
  const guard = source.slice(source.indexOf('func requireMenuKey('), source.indexOf('func textRange('));
  assert.match(guard, /frontmostPID\(\) != pid/);
  assert.match(guard, /guard isWeb else \{ throw/);
  const field = source.slice(source.indexOf('    case "KEY_CHORD":'), source.indexOf('    case "SELECT_TEXT":'));
  assert.ok(field.indexOf('try requireMenuKey(key') > 0 && field.indexOf('try requireMenuKey(key') < field.indexOf('try pressKey('));
  const paste = source.slice(source.indexOf('func pasteText('), source.indexOf('func pressMenuPath('));
  assert.ok(paste.indexOf('try requireMenuKey("cmd+v"') > 0 && paste.indexOf('try requireMenuKey("cmd+v"') < paste.indexOf('try pressKey('));
  const type = source.slice(source.indexOf('    case "TYPE_TEXT":'), source.indexOf('    case "SELECT":'));
  assert.match(type, /if isWeb, focused == \.success[^\n]*\{\s+try pressKey\("cmd\+a"/);
});

test('editing requires a window editor', () => {
  const editor = source.slice(source.indexOf('func textEditor('), source.indexOf('let checkableRoles'));
  assert.match(editor, /filename\(of: element, role: role\)\.isEmpty/);
  assert.match(editor, /kAXWindowRole/);
  const operations = source.slice(source.indexOf('func operations('), source.indexOf('func backgroundClickTarget('));
  assert.match(operations, /if textEditor\(element, role: role, surface: surface\)/);
});

test('scrolling uses a proven observed area and native vertical page controls', () => {
  const execute = source.slice(source.indexOf('func executeAction('));
  const scroll = execute.slice(execute.indexOf('    case "SCROLL_UP", "SCROLL_DOWN":'), execute.indexOf('    case "PRESS":'));
  const proven = execute.indexOf('page.targets[$0]');
  assert.ok(proven >= 0 && proven < execute.indexOf('    case "SCROLL_UP", "SCROLL_DOWN":'));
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
