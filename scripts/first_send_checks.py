#!/usr/bin/env python3
"""Offline source guard for optimistic first-turn bubble rendering and fresh-thread load skip."""
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
SUBMISSION = 'Tivano/App/Runtime/ThreadRuntime+Submission.swift'
TIMELINE = 'Tivano/App/Views/Chat/ThreadTimeline.swift'
COMPOSER = 'Tivano/App/Views/Composer/ComposerView.swift'
RUNTIME = 'Tivano/App/Runtime/ThreadRuntime.swift'
APP_MODEL = 'Tivano/App/AppModel.swift'


def block(source, marker, path):
    count = source.count(marker)
    if count != 1:
        raise ValueError(f'{path}: marker {marker!r} found {count} times, expected 1')
    start = source.index(marker)
    opening = source.find('{', start)
    if opening < 0:
        raise ValueError(f'{path}: no opening brace after {marker!r}')
    depth = 0
    for index in range(opening, len(source)):
        if source[index] == '{':
            depth += 1
        elif source[index] == '}':
            depth -= 1
            if depth == 0:
                return source[start:index + 1]
    raise ValueError(f'{path}: no closing brace for {marker!r}')


def main():
    failures = []
    try:
        runtime = (ROOT / RUNTIME).read_text(encoding='utf-8')
        submission = (ROOT / SUBMISSION).read_text(encoding='utf-8')
        timeline = (ROOT / TIMELINE).read_text(encoding='utf-8')
        composer = (ROOT / COMPOSER).read_text(encoding='utf-8')
        app_model = (ROOT / APP_MODEL).read_text(encoding='utf-8')
    except OSError as error:
        print(f'FAIL: {error}', file=sys.stderr)
        return 1

    try:
        start_turn = block(runtime, '    private func startTurn(', RUNTIME)
        send = block(runtime, '    func send(preservesHeadTiming: Bool = false) {', RUNTIME)
        interrupt_send = block(runtime, '    func interruptAndSend() {', RUNTIME)
        send_now = block(runtime, '    func sendFollowUpNow(_ id: UUID) {', RUNTIME)
        drain = block(runtime, '    private func drainPendingSend() -> Bool {', RUNTIME)
        append = block(runtime, '    private func append(_ item: TimelineItem, endsStreaming: Bool = true) {', RUNTIME)
        begin = block(submission, '    func beginSubmission(', SUBMISSION)
        transition = block(timeline, '    private static func transition(for block: DisplayBlock) -> AnyTransition {', TIMELINE)
        send_button = block(composer, 'private struct SendDraftState: View {', COMPOSER)
        begin_guard = block(start_turn, 'guard await app.beginThreadTurnAsync(threadID) else {', RUNTIME)
        runtime_init = block(runtime, '    init(threadID: UUID, app: AppModel) {', RUNTIME)
        new_thread = block(app_model, '    func newThread(affiliation choice: NewThreadAffiliation,', APP_MODEL)
        take_fresh = block(app_model, '    func takeFreshThread(_ id: UUID) -> Bool {', APP_MODEL)
    except ValueError as error:
        print(f'FAIL: {error}', file=sys.stderr)
        return 1

    append_pos = start_turn.find('append(userItem)')
    starting_pos = start_turn.find('phase = .starting')
    begin_pos = start_turn.find('await app.beginThreadTurnAsync(threadID)')
    if append_pos < 0:
        failures.append(f'{RUNTIME}: startTurn is missing append(userItem)')
    if starting_pos < 0:
        failures.append(f'{RUNTIME}: startTurn is missing phase = .starting')
    if begin_pos < 0:
        failures.append(f'{RUNTIME}: startTurn is missing await app.beginThreadTurnAsync(threadID)')
    if append_pos >= 0 and begin_pos >= 0 and append_pos >= begin_pos:
        failures.append(f'{RUNTIME}: append(userItem) must precede await app.beginThreadTurnAsync(threadID)')
    if starting_pos >= 0 and begin_pos >= 0 and starting_pos >= begin_pos:
        failures.append(f'{RUNTIME}: phase = .starting must precede await app.beginThreadTurnAsync(threadID)')

    for marker in ('remove(userItem.id)', 'turns.removeAll', 'currentTurnID = nil', 'phase = .idle'):
        if marker not in begin_guard:
            failures.append(f'{RUNTIME}: beginThreadTurnAsync failure branch missing rollback {marker!r}')
    owner_pos = begin_guard.find('if currentTurnID == turn.id')
    reset_pos = begin_guard.find('currentTurnID = nil')
    if owner_pos < 0 or reset_pos < 0 or owner_pos > reset_pos:
        failures.append(f'{RUNTIME}: failure rollback must reset turn state only while this turn still owns it')

    # The bubble is on screen from the click: everything a turn waits for comes after it.
    shown = send.find('showOutgoing(')
    if shown < 0 or shown > send.find('beginSubmission {'):
        failures.append(f'{RUNTIME}: send() must show the bubble before it starts the submission')
    if 'outgoing: showOutgoing(' not in interrupt_send:
        failures.append(f'{RUNTIME}: interruptAndSend() must show the bubble before the running turn stops')
    if send_now.count('showOutgoing(') != 2:
        failures.append(f'{RUNTIME}: sendFollowUpNow() must show the bubble both idle and over a running turn')
    once_shown = block(submission, '    func interruptOnceShown() {', SUBMISSION)
    if 'interruptOnceShown()' not in interrupt_send or 'interruptOnceShown()' not in send_now \
            or re.search(r'\binterrupt\(\)', interrupt_send + send_now) \
            or not 0 <= once_shown.find('await DrawnFrame.next()') < once_shown.find('guard hasPendingSendForUpdate, currentTurnID == turnID') < once_shown.find(' interrupt()'):
        failures.append(f'{RUNTIME}: a send over a running turn must stop it only once the bubble is drawn, and only that turn')
    if 'outgoing: pending.outgoing' not in drain or 'retireOutgoing(pending.outgoing)' not in drain:
        failures.append(f'{RUNTIME}: drainPendingSend() must hand its bubble to the turn, or retire it')
    if 'defer { retireOutgoing(outgoing) }' not in start_turn or start_turn.find('defer { retireOutgoing') > start_turn.find('await '):
        failures.append(f'{RUNTIME}: startTurn must retire a bubble whose turn never opened, on every exit')
    if 'outgoing?.startedItem()' not in start_turn or 'outgoing?.turnID' not in start_turn or 'takeOutgoing(item.id) ?? TimelineEntry(item)' not in append:
        failures.append(f'{RUNTIME}: the turn must take over the row already on screen')
    drawn = begin.find('await DrawnFrame.next()')
    if drawn < 0 or drawn > begin.find('await ensureLoaded()'):
        failures.append(f'{SUBMISSION}: beginSubmission must let the bubble be drawn before any other work')
    if runtime.count('pendingSend == nil && outgoing.isEmpty') != 2:
        failures.append(f'{RUNTIME}: a chat with a message on its way in must not be dropped from memory')
    if 'outgoing: runtime.outgoing.map(\\.entry)' not in timeline or 'DisplayBlock.turnBlockID(turnID, firstRow: entry.id)' not in timeline:
        failures.append(f'{TIMELINE}: the timeline must draw every sent message, loading or not, under the id its turn will have')
    if 'symbolEffect' in send_button or 'glyph("stop.fill", isShown: isRunning)' not in send_button:
        failures.append(f'{COMPOSER}: the send button must not redraw its symbol every frame; each redraw stalls the main thread')
    if 'first.kind == .user' not in transition:
        failures.append(f"{TIMELINE}: the user's own message must not fade in")

    if 'let fresh = app.takeFreshThread(threadID)' not in runtime_init:
        failures.append(f'{RUNTIME}: init must consume takeFreshThread(threadID) unconditionally, before any prefetch condition')
    if 'completeHistoryLoad()' not in runtime_init:
        failures.append(f'{RUNTIME}: init fresh-thread path must call completeHistoryLoad()')

    if 'freshThreadIDs.insert(thread.id)' not in new_thread:
        failures.append(f'{APP_MODEL}: newThread must insert thread.id into freshThreadIDs')
    if 'freshThreadIDs.remove(id)' not in take_fresh:
        failures.append(f'{APP_MODEL}: takeFreshThread must remove id from freshThreadIDs')

    if failures:
        for failure in failures:
            print(f'FAIL: {failure}', file=sys.stderr)
        return 1
    print('OK: optimistic first-send bubble ordering, rollback and fresh-thread load skip are intact')
    return 0


if __name__ == '__main__':
    sys.exit(main())
