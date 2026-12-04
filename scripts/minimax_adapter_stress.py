#!/usr/bin/env python3
"""Exercise the production MiniMax ACP adapter against an offline fault peer.

No app launch, installed provider, credentials or network. Reuses the existing
ACP source extraction and fail-closed service shims; never rewrites source code.
"""
import base64
import json
import os
from pathlib import Path
import runpy
import shlex
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import zlib


def _png_chunk(tag, body):
    return (struct.pack('>I', len(body)) + tag + body
            + struct.pack('>I', zlib.crc32(tag + body) & 0xffffffff))


PNG_BYTES = (
    b'\x89PNG\r\n\x1a\n'
    + _png_chunk(b'IHDR', struct.pack('>IIBBBBB', 1, 1, 8, 2, 0, 0, 0))
    + _png_chunk(b'IDAT', zlib.compress(b'\x00\xff\x00\x00'))
    + _png_chunk(b'IEND', b'')
)


def _valid_base64(value):
    if not isinstance(value, str) or not value:
        return False
    try:
        return len(base64.b64decode(value, validate=True)) > 0
    except Exception:
        return False


CASES = (
    'success', 'question', 'auth-required', 'permission-mismatch',
    'invalid-json', 'invalid-envelope', 'missing-result', 'unknown-stop',
    'eof', 'cancel-silent', 'internal-detail', 'internal-start',
    'effort-discovery', 'effort-switch', 'effort-revoked', 'empty-variant', 'empty-variant-api',
    'auth-global', 'auth-china', 'auth-signed-out', 'auth-provider-kinds',
    'images-advertised', 'images-unsupported',
    'token-spend', 'single-session-effort-probe', 'process-scoped-permission',
    'legacy-permission-restore-upgrade',
    'resume-082', 'resume-legacy-load', 'local-exit-initialize',
)

PEER = r'''
import json, os, pathlib, sys
case = os.environ['DSH_TEST_CASE']
root = pathlib.Path(os.environ['DSH_TEST_ROOT'])
(root / 'peer.pid').write_text(str(os.getpid()))
session_id = 'fixture-session'
permission = (root / 'initial-permission.txt').read_text().strip() if (root / 'initial-permission.txt').exists() else 'bypassPermissions'
model = 'm:fixture:offline:u'
thinking_model = 'm:subscription:Flash%20%5Bpreview%5D:v:thinking%3Aextended'
plain_model = 'm:subscription:Flash%20%5Bpreview%5D:u'
effort = 'deep'
revoked = False
pending = None
v082_cases = {
    'auth-global', 'auth-china', 'auth-signed-out',
    'images-advertised', 'images-unsupported',
    'token-spend', 'single-session-effort-probe', 'process-scoped-permission',
    'legacy-permission-restore-upgrade', 'resume-082',
}
def send(value):
    print(json.dumps({'jsonrpc': '2.0', **value}), flush=True)
def options():
    ids = ['m:fixture:offline:u', thinking_model, plain_model] if case.startswith('effort-') or case.startswith('empty-variant') or case == 'single-session-effort-probe' else [model]
    if case.startswith('empty-variant'): ids.append('m:subscription:Flash%20%5Bpreview%5D:v:')
    perm_option = {'type': 'select', 'id': 'permissionMode', 'category': '_permission', 'currentValue': permission,
                   'options': [{'value': v, 'name': v} for v in ['default', 'auto', 'bypassPermissions']]}
    if case in ('process-scoped-permission', 'legacy-permission-restore-upgrade'):
        perm_option['_meta'] = {'minimax-code/scope': 'process'}
    result = [
      {'type': 'select', 'id': 'model', 'category': 'model', 'currentValue': model,
       'options': [{'value': value, 'name': value} for value in ids]},
      {'type': 'select', 'id': 'mode', 'category': 'mode', 'currentValue': 'code',
       'options': [{'value': 'code', 'name': 'Code'}, {'value': 'plan', 'name': 'Plan'}]},
      perm_option]
    if model == thinking_model and not revoked:
        result.append({'type': 'select', 'id': 'thinkingEffort', 'category': 'thought_level',
                       'currentValue': effort,
                       'options': [{'value': v, 'name': v} for v in ['minimal', 'deep']]})
    return result
for line in sys.stdin:
    message = json.loads(line)
    with (root / 'wire.jsonl').open('a') as log:
        log.write(json.dumps(message) + '\n')
    method = message.get('method')
    ident = message.get('id')
    if method == 'initialize':
        if case == 'local-exit-initialize':
            print('secret-stderr-token', file=sys.stderr, flush=True)
            sys.exit(42)
        if case.startswith('empty-variant') or case == 'resume-legacy-load':
            version = '0.6.12'
        elif case in v082_cases:
            version = '0.8.2'
        else:
            version = 'offline'
        caps = {'loadSession': True}
        if case == 'images-advertised':
            caps['promptCapabilities'] = {'image': True}
        elif case == 'images-unsupported':
            caps['promptCapabilities'] = {'image': False}
        if case == 'resume-082':
            caps['sessionCapabilities'] = {'resume': {}}
        init_result = {'protocolVersion': 1,
                       'agentInfo': {'name': 'minimax-code', 'version': version},
                       'agentCapabilities': caps}
        if case in ('auth-global', 'auth-china', 'auth-signed-out'):
            client_caps = message.get('params', {}).get('clientCapabilities', {})
            auth_caps = client_caps.get('auth') if isinstance(client_caps, dict) else None
            if isinstance(auth_caps, dict) and auth_caps.get('terminal') is True:
                init_result['authMethods'] = [
                    {'id': 'minimax-code-login', 'name': 'MiniMax Code Login'},
                    {'id': 'minimax-code-login-global', 'name': 'MiniMax Code Global Login'},
                ]
            else:
                init_result['authMethods'] = []
        send({'id': ident, 'result': init_result})
    elif method == 'authenticate':
        method_id = message.get('params', {}).get('methodId')
        if case == 'auth-global':
            if method_id == 'minimax-code-login-global':
                send({'id': ident, 'result': {}})
            else:
                send({'id': ident, 'error': {'code': -32000, 'message': 'Authentication required'}})
        elif case == 'auth-china':
            if method_id == 'minimax-code-login':
                send({'id': ident, 'result': {}})
            else:
                send({'id': ident, 'error': {'code': -32000, 'message': 'Authentication required'}})
        elif case == 'auth-signed-out':
            send({'id': ident, 'error': {'code': -32000, 'message': 'Authentication required'}})
        else:
            send({'id': ident, 'result': {}})
    elif method == 'session/new':
        if case == 'internal-start':
            send({'id': ident, 'error': {'code': -32603, 'message': 'Internal error',
                  'data': {'details': 'private-fixture-details Bearer fixture-secret'}}})
        elif case == 'auth-required':
            send({'id': ident, 'error': {'code': -32000, 'message': 'Authentication required: Run mcode login'}})
        else:
            session_id = 'fixture-session'
            send({'id': ident, 'result': {'sessionId': session_id, 'configOptions': options()}})
    elif method == 'session/resume':
        session_id = message.get('params', {}).get('sessionId', 'fixture-session')
        send({'id': ident, 'result': {'sessionId': session_id, 'configOptions': options()}})
    elif method == 'session/load':
        session_id = message.get('params', {}).get('sessionId', 'fixture-session')
        send({'id': ident, 'result': {'sessionId': session_id, 'configOptions': options()}})
    elif method == 'session/set_config_option':
        if message['params']['configId'] == 'permissionMode' and case != 'permission-mismatch':
            permission = message['params']['value']
        if message['params']['configId'] == 'model':
            model = message['params']['value']
            effort = 'deep'
        if message['params']['configId'] == 'thinkingEffort':
            if model != thinking_model or revoked or message['params']['value'] not in ['minimal', 'deep']:
                send({'id': ident, 'error': {'code': -32602, 'message': 'Invalid params'}})
                continue
            effort = message['params']['value']
        # Real mcode sends the full snapshot both as a notification and in its reply.
        send({'method': 'session/update', 'params': {'sessionId': session_id,
              'update': {'sessionUpdate': 'config_option_update', 'configOptions': options()}}})
        send({'id': ident, 'result': {'configOptions': options()}})
    elif method == 'session/prompt':
        pending = ident
        if case == 'internal-detail':
            send({'id': ident, 'error': {'code': -32603, 'message': 'Internal error',
                  'data': {'details': 'fetch failed Authorization: Bearer fixture-secret'}}})
        elif case == 'invalid-json':
            print('not json', flush=True)
        elif case == 'invalid-envelope':
            send({'id': ident, 'result': {}, 'error': {'code': -1, 'message': 'both'}})
        elif case == 'missing-result':
            send({'id': ident})
        elif case == 'unknown-stop':
            send({'id': ident, 'result': {'stopReason': 'unexpected'}})
        elif case == 'eof':
            sys.exit(7)
        elif case == 'cancel-silent':
            pass
        elif case == 'question':
            send({'id': 'question-1', 'method': 'elicitation/create', 'params': {
                'sessionId': session_id, 'mode': 'form', 'message': 'Choose',
                'requestedSchema': {'type': 'object', 'required': ['answer'], 'properties': {
                    'answer': {'type': 'string', 'oneOf': [{'const': 'wire-value', 'title': 'Human label'}]}}}}})
        else:
            if case == 'effort-revoked':
                revoked = True
                send({'method': 'session/update', 'params': {'sessionId': session_id,
                      'update': {'sessionUpdate': 'config_option_update', 'configOptions': options()}}})
            send({'method': 'session/update', 'params': {'sessionId': session_id,
                'update': {'sessionUpdate': 'agent_message_chunk', 'content': {'type': 'text', 'text': 'fixture reply'}}}})
            prompt_result = {'stopReason': 'end_turn'}
            if case == 'token-spend':
                prompt_result['usage'] = {
                    'totalTokens': 1500,
                    'inputTokens': 1000,
                    'outputTokens': 400,
                    'thoughtTokens': 100,
                    'cachedReadTokens': 250,
                }
            send({'id': ident, 'result': prompt_result})
    elif ident == 'question-1' and 'result' in message:
        valid = message['result'].get('content', {}).get('answer') == 'wire-value'
        send({'id': pending, 'result': {'stopReason': 'end_turn' if valid else 'refusal'}})
'''

HARNESS = r'''
import Foundation
import Darwin

struct Failure: Error { let message: String }
@main struct Harness {
    @MainActor static func main() async {
        let environment = ProcessInfo.processInfo.environment
        let name = environment["DSH_TEST_CASE"]!
        let root = URL(fileURLWithPath: environment["DSH_TEST_ROOT"]!)
        var configuration = SessionConfiguration(provider: .minimaxCode,
            executable: URL(fileURLWithPath: CommandLine.arguments[1]), workingDirectory: root,
            environment: environment, runtimeMode: .supervised, interactionMode: .build)
        if name == "resume-082" { configuration.resumeID = "existing-session-082" }
        if name == "resume-legacy-load" { configuration.resumeID = "legacy-session-0612" }
        let session = ACPSession(configuration: configuration)
        var ends: [TurnStatus] = []
        var text = ""
        var questionLabel = ""
        var failed = false
        var failureDetails: [String] = []
        var exits = 0
        var latestModels: [ModelOption] = []
        var tokenSpends: [TokenSpend] = []
        var notices: [Notice] = []
        let thinkingModel = "m:subscription:Flash%20%5Bpreview%5D:v:thinking%3Aextended"
        let plainModel = "m:subscription:Flash%20%5Bpreview%5D:u"
        func require(_ condition: Bool, _ message: String) throws {
            if !condition { throw Failure(message: message) }
        }
        func makeImageAttachment() throws -> Attachment {
            let pngData = Data([UInt8]([__PNG_BYTES__]))
            let fileURL = root.appendingPathComponent("pixel.png")
            try pngData.write(to: fileURL)
            return Attachment(name: "pixel.png", path: fileURL.path, mimeType: "image/png")
        }
        func writeProviderList(_ json: String) throws {
            try Data(json.utf8).write(to: root.appendingPathComponent("provider-list.json"))
        }
        func waitForPeerExit() async {
            let pidURL = root.appendingPathComponent("peer.pid")
            guard let raw = try? String(contentsOf: pidURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
                  let pid = Int32(raw), pid > 0 else { return }
            let deadline = Date.now.addingTimeInterval(3)
            while kill(pid, 0) == 0, Date.now < deadline {
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        session.onEvent = { [weak session] event in
            switch event {
            case .turnCompleted(let status, let error):
                ends.append(status)
                if let error { failureDetails.append(error) }
            case .models(let list, _): latestModels = list
            case .tokenSpend(let spend): tokenSpends.append(spend)
            case .notice(let notice): notices.append(notice)
            case .exited: exits += 1
            case .messageDelta(_, let value): text += value
            case .question(let request):
                questionLabel = request.questions.first?.choices.first?.label ?? ""
                session?.answerQuestion(request.id, answers: ["answer": [questionLabel]])
            default: break
            }
        }
        do {
            if name == "auth-global" {
                try writeProviderList(#"{"providers":[{"kind":"minimax-oauth","active":true}]}"#)
                let prefDir = URL(fileURLWithPath: environment["HOME"]!)
                    .appendingPathComponent(".minimax/preferences", isDirectory: true)
                try FileManager.default.createDirectory(at: prefDir, withIntermediateDirectories: true)
                try Data(#"{"version":1,"regions":{"prod":"en"}}"#.utf8)
                    .write(to: prefDir.appendingPathComponent("mcode-region.json"))
                let auth = await ACPSession.minimaxCodeAuthentication(
                    executable: configuration.executable!, environment: environment)
                await waitForPeerExit()
                try require(auth.auth == .signedIn("Token Plan (Global)"), "Expected .signedIn(\"Token Plan (Global)\") for auth-global, got \(auth.auth)")
                try require(auth.message == nil, "Expected nil message for auth-global, got \(String(describing: auth.message))")
                let loginCommand = ACPSession.miniMaxLoginCommand(environment: environment)
                try require(loginCommand == "mcode login --region global", "Expected global login command, got '\(loginCommand)'")
                print("PASS \(name)")
                exit(0)
            }
            if name == "auth-china" {
                try writeProviderList(#"{"providers":[{"kind":"minimax-oauth","active":true}]}"#)
                let auth = await ACPSession.minimaxCodeAuthentication(
                    executable: configuration.executable!, environment: environment)
                await waitForPeerExit()
                try require(auth.auth == .signedIn("Token Plan (China)"), "Expected .signedIn(\"Token Plan (China)\") for auth-china, got \(auth.auth)")
                try require(auth.message == nil, "Expected nil message for auth-china, got \(String(describing: auth.message))")
                let loginCommand = ACPSession.miniMaxLoginCommand(environment: environment)
                try require(loginCommand == "mcode login", "Expected China login command, got '\(loginCommand)'")
                print("PASS \(name)")
                exit(0)
            }
            if name == "auth-signed-out" {
                try writeProviderList(#"{"providers":[{"kind":"minimax-oauth","active":true}]}"#)
                let auth = await ACPSession.minimaxCodeAuthentication(
                    executable: configuration.executable!, environment: environment)
                await waitForPeerExit()
                try require(auth.auth == .signedOut, "Expected .signedOut for auth-signed-out, got \(auth.auth)")
                try require(auth.message == nil, "Expected nil message for auth-signed-out, got \(String(describing: auth.message))")
                print("PASS \(name)")
                exit(0)
            }
            if name == "auth-provider-kinds" {
                try writeProviderList(#"{"providers":[{"kind":"minimax-api-key","active":true,"hasApiKey":true}]}"#)
                let apiKeyCN = await ACPSession.minimaxCodeAuthentication(
                    executable: configuration.executable!, environment: environment)
                try require(apiKeyCN.auth == .signedIn("API key (China)"), "Expected .signedIn(\"API key (China)\") for minimax-api-key CN, got \(apiKeyCN.auth)")
                try require(apiKeyCN.message == nil, "Expected nil message for minimax-api-key CN, got \(String(describing: apiKeyCN.message))")

                var globalEnv = environment
                globalEnv["MAVIS_REGION"] = "global"
                let apiKeyGlobal = await ACPSession.minimaxCodeAuthentication(
                    executable: configuration.executable!, environment: globalEnv)
                try require(apiKeyGlobal.auth == .signedIn("API key (Global)"), "Expected .signedIn(\"API key (Global)\") for minimax-api-key Global, got \(apiKeyGlobal.auth)")
                try require(apiKeyGlobal.message == nil, "Expected nil message for minimax-api-key Global, got \(String(describing: apiKeyGlobal.message))")

                try writeProviderList(#"{"providers":[{"kind":"minimax-api-key","active":true,"hasApiKey":false}]}"#)
                let apiKeyMissing = await ACPSession.minimaxCodeAuthentication(
                    executable: configuration.executable!, environment: environment)
                try require(apiKeyMissing.auth == .signedOut, "Expected .signedOut for missing minimax-api-key, got \(apiKeyMissing.auth)")
                try require(apiKeyMissing.message?.contains("mcode provider set-minimax-key") == true,
                            "Expected set-minimax-key guidance for missing minimax-api-key, got \(String(describing: apiKeyMissing.message))")

                try writeProviderList(#"{"providers":[{"kind":"custom","active":true,"hasApiKey":true}]}"#)
                let custom = await ACPSession.minimaxCodeAuthentication(
                    executable: configuration.executable!, environment: environment)
                try require(custom.auth == .signedIn("API key"), "Expected .signedIn(\"API key\") for custom, got \(custom.auth)")
                try require(custom.message == nil, "Expected nil message for custom, got \(String(describing: custom.message))")

                try writeProviderList(#"{"providers":[{"kind":"subscription","active":true,"modelAccess":{"bindingKind":"subscription","status":"active"}}]}"#)
                let sub = await ACPSession.minimaxCodeAuthentication(
                    executable: configuration.executable!, environment: environment)
                try require(sub.auth == .signedIn("Managed provider"), "Expected .signedIn(\"Managed provider\") for subscription, got \(sub.auth)")
                try require(sub.message == nil, "Expected nil message for subscription, got \(String(describing: sub.message))")

                try writeProviderList(#"{"providers":[{"kind":"public","active":true,"modelAccess":{"bindingKind":"public","status":"disconnected"}}]}"#)
                let pub = await ACPSession.minimaxCodeAuthentication(
                    executable: configuration.executable!, environment: environment)
                try require(pub.auth == .signedOut, "Expected .signedOut for disconnected public, got \(pub.auth)")

                try writeProviderList(#"{"providers":[{"kind":"codex-oauth","active":true,"status":{"state":"connected"}}]}"#)
                let codex = await ACPSession.minimaxCodeAuthentication(
                    executable: configuration.executable!, environment: environment)
                try require(codex.auth == .signedIn("OpenAI Codex"), "Expected .signedIn(\"OpenAI Codex\") for codex-oauth, got \(codex.auth)")
                try require(codex.message == nil, "Expected nil message for codex-oauth, got \(String(describing: codex.message))")

                print("PASS \(name)")
                exit(0)
            }
            if name == "effort-discovery" || name == "single-session-effort-probe" || name.hasPrefix("empty-variant") {
                let list = try await ACPSession.probeModels(provider: .minimaxCode,
                    executable: configuration.executable!, environment: environment)
                try require(list.first { $0.id == thinkingModel }?.efforts == ["minimal", "deep"], "Missing exact advertised effort scale")
                try require(list.first { $0.id == plainModel }?.efforts == [], "Variant inherited another variant's scale")
                try require(list.first { $0.isDefault }?.id == "m:fixture:offline:u", "Probe changed default model")
                if name == "empty-variant-api" {
                    try require(list.contains { $0.id.hasSuffix(":v:") }, "Working API-key variant was hidden")
                }
                if name == "empty-variant" {
                    try require(!list.contains { $0.id.hasSuffix(":v:") }, "Known broken empty variant remained selectable")
                    _ = try await session.start()
                    var rejected = false
                    do {
                        try await session.send(TurnInput(text: "must not send", images: [],
                            model: "m:subscription:Flash%20%5Bpreview%5D:v:", effort: nil,
                            runtimeMode: .supervised, interactionMode: .build))
                    } catch { rejected = error.localizedDescription.contains("thinking variant") }
                    try require(rejected, "Saved broken selection did not receive recovery guidance")
                    await session.stopAndWait(timeout: 5)
                }
                print("PASS \(name)")
                exit(0)
            }
            if name == "legacy-permission-restore-upgrade" {
                UserDefaults.standard.set("default", forKey: "miniMaxOriginalPermissionMode")
                _ = try await session.start()
                for turn in 1...2 {
                    try await session.send(TurnInput(text: "offline fixture", images: [], model: nil,
                        effort: nil, runtimeMode: .supervised, interactionMode: .build))
                    let deadline = Date.now.addingTimeInterval(8)
                    while ends.count < turn, Date.now < deadline {
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    try require(ends.count == turn, "Missing completion on turn \(turn)")
                }
                try require(notices.count == 1, "Expected 1 legacy-permission warning, got \(notices.count)")
                try require(notices[0].message.contains("bypassPermissions") && notices[0].message.contains("default"),
                            "Legacy-permission warning missing modes: '\(notices[0].message)'")
                try require(UserDefaults.standard.string(forKey: "miniMaxOriginalPermissionMode") == "default",
                            "In-process switch falsely cleared unrestored legacy permission record")
                await session.stopAndWait(timeout: 5)

                // Now simulate the user restoring config.yaml back to "default" in terminal mcode.
                try Data("default\n".utf8).write(to: root.appendingPathComponent("initial-permission.txt"))
                let restoredSession = ACPSession(configuration: configuration)
                var secondNotices: [Notice] = []
                restoredSession.onEvent = { event in
                    if case .notice(let notice) = event { secondNotices.append(notice) }
                }
                _ = try await restoredSession.start()
                try require(secondNotices.isEmpty, "Unexpected warning after user restored mode: \(secondNotices)")
                try require(UserDefaults.standard.string(forKey: "miniMaxOriginalPermissionMode") == nil,
                            "Restored mode did not clear legacy permission record")
                await restoredSession.stopAndWait(timeout: 5)
                print("PASS \(name)")
                exit(0)
            }
            var startError: Error?
            var startedSessionID: String?
            do { startedSessionID = try await session.start() } catch { startError = error }
            if name == "auth-required" || name == "permission-mismatch" || name == "internal-start" || name == "local-exit-initialize" {
                try require(startError != nil, "Startup must fail before prompt")
                try require(!session.isRunning, "Failed startup retained its connection")
                if name == "internal-start" {
                    let detail = startError?.localizedDescription ?? ""
                    try require(detail.contains("session/new") && detail.contains("-32603"), "Lost failure phase or code")
                    try require(!detail.contains("fixture-secret") && !detail.contains("private-fixture"), "Leaked raw diagnostic")
                    try require(exits == 0, "Startup error also emitted an exit failure")
                }
                if name == "local-exit-initialize" {
                    let detail = startError?.localizedDescription ?? ""
                    try require(detail.contains("initialize") && detail.contains("42"), "Lost failure phase or exit code: \(detail)")
                    try require(!detail.contains("-32000"), "Misreported local exit as ACP -32000: \(detail)")
                    try require(!detail.contains("secret-stderr-token"), "Leaked stderr into error: \(detail)")
                    try require(exits == 0, "Startup error also emitted an exit failure")
                }
            } else if name == "images-unsupported" {
                if let startError { throw startError }
                let attachment = try makeImageAttachment()
                var imageError: Error?
                do {
                    try await session.send(TurnInput(text: "offline fixture", images: [attachment], model: nil,
                        effort: nil, runtimeMode: .supervised, interactionMode: .build))
                } catch { imageError = error }
                let detail = imageError?.localizedDescription ?? ""
                try require(detail.contains("does not accept images"), "Expected image rejection, got '\(detail)'")
                try require(ends.isEmpty, "Rejected image input completed a turn")
            } else {
                if let startError { throw startError }
                if name == "resume-082" {
                    try require(startedSessionID == "existing-session-082", "Wrong resumed session ID: \(String(describing: startedSessionID))")
                }
                if name == "resume-legacy-load" {
                    try require(startedSessionID == "legacy-session-0612", "Wrong loaded session ID: \(String(describing: startedSessionID))")
                }
                let count = name == "effort-switch" ? 3 : name == "success" ? 2 : 1
                for turn in 1...count {
                    let selected = name.hasPrefix("effort-") ? (turn == 2 ? plainModel : thinkingModel) : nil
                    let effort = selected == thinkingModel ? (turn == 3 ? "deep" : "minimal") : nil
                    let images = name == "images-advertised" ? [try makeImageAttachment()] : []
                    try await session.send(TurnInput(text: "offline fixture", images: images, model: selected,
                        effort: effort, runtimeMode: .supervised, interactionMode: .build))
                    if name == "cancel-silent" { await session.interrupt() }
                    let deadline = Date.now.addingTimeInterval(8)
                    while ends.count < turn, Date.now < deadline {
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    try require(ends.count == turn, "Missing or duplicate completion")
                }
                let completedCases: Set<String> = [
                    "success", "question", "images-advertised", "token-spend",
                    "process-scoped-permission", "resume-082", "resume-legacy-load",
                ]
                let expected = completedCases.contains(name) || name.hasPrefix("effort-") ? "completed"
                    : name == "cancel-silent" ? "interrupted" : "failed"
                try require(ends.allSatisfy { String(describing: $0) == expected }, "Wrong turn status")
                if name == "success" { try require(text == "fixture replyfixture reply", "Lost stream content") }
                if name == "question" { try require(questionLabel == "Human label", "Wire ID shown as title") }
                if name == "images-advertised" || name == "process-scoped-permission" || name == "resume-082" || name == "resume-legacy-load" {
                    try require(text == "fixture reply", "Lost stream content")
                }
                if expected != "completed" { try require(!session.isRunning, "Failed turn retained connection") }
                if name == "internal-detail" {
                    try require(failureDetails.count == 1 && exits == 0, "Duplicate failure")
                    let detail = failureDetails.first ?? ""
                    try require(detail.contains("session/prompt") && detail.contains("-32603") && detail.contains("network"), "Lost safe diagnostic")
                    try require(!detail.contains("fixture-secret") && !detail.contains("Bearer"), "Leaked secret")
                }
                if name == "token-spend" {
                    try require(tokenSpends.count == 1, "Expected 1 tokenSpend event, got \(tokenSpends.count)")
                    let spend = tokenSpends[0]
                    try require(spend.provider == .minimaxCode, "Wrong tokenSpend provider: \(spend.provider)")
                    try require(spend.totalTokens == 1500, "Wrong totalTokens: \(spend.totalTokens)")
                    try require(spend.inputTokens == 1000, "Wrong inputTokens: \(String(describing: spend.inputTokens))")
                    try require(spend.outputTokens == 400, "Wrong outputTokens: \(String(describing: spend.outputTokens))")
                    try require(spend.cachedInputTokens == 250, "Wrong cachedInputTokens: \(String(describing: spend.cachedInputTokens))")
                }
                if name == "effort-revoked" {
                    try require(latestModels.first { $0.id == thinkingModel }?.efforts == [], "Revoked effort survived full snapshot")
                    var rejected = false
                    do {
                        try await session.send(TurnInput(text: "must not send", images: [], model: thinkingModel,
                            effort: "deep", runtimeMode: .supervised, interactionMode: .build))
                    } catch { rejected = true }
                    try require(rejected && ends.count == 1, "Unadvertised effort reached prompt")
                }
            }
        } catch {
            failed = true
            print("FAIL \(name): \(error)")
        }
        await session.stopAndWait(timeout: 5)
        print("\(failed ? "FAIL" : "PASS") \(name)")
        exit(failed ? 1 : 0)
    }
}
'''


def main():
    if sys.platform != 'darwin':
        raise SystemExit('Requires macOS and Xcode')
    root = Path(__file__).resolve().parents[1]
    parent = root / 'build.noindex/minimax-code'
    parent.mkdir(parents=True, exist_ok=True)
    out = Path(tempfile.mkdtemp(prefix='offline-', dir=parent))
    kit = out / 'kit'
    kit.mkdir()
    shutil.copy(root / 'scripts/fixtures/dsh_adapter/Shims.swift', kit)
    png_literal = ', '.join(str(byte) for byte in PNG_BYTES)
    (kit / 'Harness.swift').write_text(HARNESS.replace('__PNG_BYTES__', png_literal))
    (kit / 'peer.py').write_text(PEER)
    peer = kit / 'mcode-fixture'
    peer.write_text('#!/bin/sh\nexec ' + shlex.quote(str(Path(sys.executable).resolve()))
                    + ' ' + shlex.quote(str(kit / 'peer.py')) + '\n')
    peer.chmod(0o700)
    policy = out / 'offline.sb'
    policy.write_text(runpy.run_path(str(root / 'scripts/dsh_adapter_stress.py'))['sandbox_policy'](out))
    sources = runpy.run_path(str(root / 'scripts/fixtures/dsh_adapter/prepare.py'))['prepare'](root, kit)
    results = []

    def run(args, name, timeout):
        directory = out / name
        directory.mkdir()
        for child in ('home', 'tmp', 'cache'):
            (directory / child).mkdir()
        env = {'PATH': '/usr/bin:/bin:/usr/sbin:/sbin', 'HOME': str(directory / 'home'),
               'TMPDIR': str(directory / 'tmp') + '/', 'DSH_TEST_ROOT': str(directory),
               'DSH_TEST_CASE': name, 'LANG': 'en_US.UTF-8', 'PYTHONDONTWRITEBYTECODE': '1',
               'CLANG_MODULE_CACHE_PATH': str(directory / 'cache')}
        if 'DEVELOPER_DIR' in os.environ:
            env['DEVELOPER_DIR'] = os.environ['DEVELOPER_DIR']
        with (directory / 'process.log').open('w') as log:
            process = subprocess.Popen(['/usr/bin/sandbox-exec', '-f', str(policy), *args],
                                       cwd=directory, env=env, start_new_session=True,
                                       stdout=log, stderr=subprocess.STDOUT)
            try:
                process.wait(timeout=timeout)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait()
        return process.returncode

    compiler = subprocess.check_output(['/usr/bin/xcrun', '--find', 'swiftc'], text=True).strip()
    sdk = subprocess.check_output(['/usr/bin/xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip()
    status = run([compiler, '-swift-version', '5', '-parse-as-library',
                  '-target', 'arm64-apple-macos15.0', '-sdk', sdk, '-module-name', 'MiniMaxAdapterStress',
                  '-module-cache-path', str(out / 'compile/cache'), '-o', str(kit / 'adapter'), *sources], 'compile', 180)
    if status == 0:
        for case in CASES:
            status = run([str(kit / 'adapter'), str(peer)], case, 30)
            wire_file = out / case / 'wire.jsonl'
            wire = [json.loads(line) for line in wire_file.read_text().splitlines()] if wire_file.exists() else []
            prompts = [i for i, event in enumerate(wire) if event.get('method') == 'session/prompt']
            confirmations = [i for i, event in enumerate(wire) if event.get('method') == 'session/set_config_option'
                             and event.get('params', {}).get('configId') == 'permissionMode'
                             and event['params'].get('value') == 'default']
            permission_order = all(any(j < i for j in confirmations) for i in prompts)
            rejected = case in (
                'auth-required', 'permission-mismatch', 'internal-start',
                'effort-discovery', 'empty-variant', 'empty-variant-api',
                'auth-global', 'auth-china', 'auth-signed-out', 'auth-provider-kinds',
                'images-unsupported', 'single-session-effort-probe', 'local-exit-initialize',
            )
            pid_file = out / case / 'peer.pid'
            alive = False
            if pid_file.exists():
                try:
                    os.kill(int(pid_file.read_text()), 0)
                    alive = True
                except ProcessLookupError:
                    pass
            selection_values = [event['params']['value'] for event in wire
                                if event.get('method') == 'session/set_config_option'
                                and event.get('params', {}).get('configId') == 'model']
            allowed_models = {'m:fixture:offline:u',
                              'm:subscription:Flash%20%5Bpreview%5D:v:thinking%3Aextended',
                              'm:subscription:Flash%20%5Bpreview%5D:u',
                              'm:subscription:Flash%20%5Bpreview%5D:v:'}
            exact_ids = all(value in allowed_models for value in selection_values)
            extra_ok = True
            if case == 'auth-global':
                auth_calls = [event for event in wire if event.get('method') == 'authenticate']
                extra_ok = any(event.get('params', {}).get('methodId') == 'minimax-code-login-global' for event in auth_calls)
            elif case == 'auth-china':
                auth_calls = [event for event in wire if event.get('method') == 'authenticate']
                extra_ok = any(event.get('params', {}).get('methodId') == 'minimax-code-login' for event in auth_calls)
            elif case == 'auth-signed-out':
                auth_calls = [event for event in wire if event.get('method') == 'authenticate']
                extra_ok = bool(auth_calls)
            elif case == 'images-advertised':
                prompt_blocks = [
                    block
                    for i in prompts
                    for block in (wire[i].get('params', {}).get('prompt') or [])
                    if isinstance(block, dict)
                ]
                extra_ok = bool(prompts) and any(
                    block.get('type') == 'image'
                    and block.get('mimeType') == 'image/png'
                    and _valid_base64(block.get('data'))
                    for block in prompt_blocks
                )
            elif case == 'single-session-effort-probe':
                init_calls = [event for event in wire if event.get('method') == 'initialize']
                extra_ok = len(init_calls) == 1
            elif case in ('process-scoped-permission', 'legacy-permission-restore-upgrade'):
                restores = [
                    event for event in wire
                    if event.get('method') == 'session/set_config_option'
                    and event.get('params', {}).get('configId') == 'permissionMode'
                    and event.get('params', {}).get('value') == 'bypassPermissions'
                ]
                extra_ok = bool(prompts) and bool(confirmations) and not restores
            elif case == 'resume-082':
                resume_calls = [event for event in wire if event.get('method') == 'session/resume']
                load_calls = [event for event in wire if event.get('method') == 'session/load']
                new_calls = [event for event in wire if event.get('method') == 'session/new']
                extra_ok = (
                    len(resume_calls) == 1
                    and resume_calls[0].get('params', {}).get('sessionId') == 'existing-session-082'
                    and not load_calls
                    and not new_calls
                    and bool(prompts)
                )
            elif case == 'resume-legacy-load':
                load_calls = [event for event in wire if event.get('method') == 'session/load']
                resume_calls = [event for event in wire if event.get('method') == 'session/resume']
                new_calls = [event for event in wire if event.get('method') == 'session/new']
                extra_ok = (
                    len(load_calls) == 1
                    and load_calls[0].get('params', {}).get('sessionId') == 'legacy-session-0612'
                    and not resume_calls
                    and not new_calls
                    and bool(prompts)
                )
            elif case == 'local-exit-initialize':
                init_calls = [event for event in wire if event.get('method') == 'initialize']
                extra_ok = len(init_calls) == 1
            passed = status == 0 and permission_order and not alive and exact_ids and (not rejected or not prompts) and extra_ok
            results.append({'case': case, 'exit': status, 'passed': passed, 'peerAlive': alive})
    summary = {'artifacts': str(out), 'passed': len(results) == len(CASES) and all(r['passed'] for r in results),
               'results': results, 'providerEvidence': 'simulated ACP peer; no authenticated model calls'}
    (out / 'summary.json').write_text(json.dumps(summary, indent=2) + '\n')
    print(json.dumps(summary, indent=2))
    return 0 if summary['passed'] else 1


if __name__ == '__main__':
    raise SystemExit(main())
