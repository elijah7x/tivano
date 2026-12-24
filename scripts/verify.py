#!/usr/bin/env python3
"""Local main merge gate. Default mode runs matched fast checks and builds the app only when app-build inputs changed. Use --slow for matched slow checks, --all for all offline checks plus build, or --list to inspect selection without running checks."""
import argparse
from concurrent.futures import FIRST_COMPLETED, ThreadPoolExecutor, wait
from dataclasses import dataclass
from datetime import datetime, timezone
import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import queue
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import uuid

ROOT = Path(__file__).resolve().parents[1]


def paths(prefix, names):
    return tuple(prefix + name for name in names.split())


SUPPORT = 'Tivano/Core/Support/'
MODELS = 'Tivano/Core/Models/'
PROVIDERS = 'Tivano/Services/Providers/'
DOMAIN = ('scripts/local_control_domain_checks.py',)
TASK_SOURCES = (
    'Tivano/App/AppModel.swift', 'Tivano/Services/Store/Storage.swift',
    *paths(SUPPORT, 'Coding.swift StoragePaths.swift'),
    *paths(MODELS, 'LocalControl.swift Library.swift ProviderAccount.swift Chimera.swift Hydra.swift Hydra2.swift'),
    'Tivano/Core/Support/Text.swift',
)
ACP_SOURCES = (
    *paths(PROVIDERS, 'ACPCapabilities.swift ACPSession.swift ACPSession+Antigravity.swift ACPSession+CommandCode.swift ACPSession+Kimi.swift ACPSession+MiniMax.swift DshCLI.swift DshPatches.swift DshReportGuard.swift '
           'DshMarketplace.swift DshMarketplaceBootstrap.swift ACPQuestionForm.swift '
           'ProviderSession.swift SessionSupport.swift ProviderRegistry.swift'),
    *paths(SUPPORT, 'JSONRPC.swift StdioProcess.swift StreamCoalescing.swift StdioFramer.swift JSONValue.swift '
           'StoragePaths.swift Text.swift Coding.swift ShellReadOnlyApproval.swift'),
    *paths(MODELS, 'Provider.swift BYOKConfig.swift ModelFamilies.swift DshAgentMode.swift ZaiRegion.swift '
           'Requests.swift TokenSpend.swift Timeline.swift ProviderAccount.swift Voice.swift'),
)
SWIFT = ('macOS', 'xcrun')


@dataclass(frozen=True)
class Check:
    name: str
    layer: str
    arguments: tuple
    timeout: int
    prerequisites: tuple
    triggers: tuple
    output: str = 'temporary directory'
    serial: bool = False

    def command(self, run, git, short=None):
        values = {'out': str(run / self.name), 'short': str(short), 'git': git}
        return [sys.executable, '-B', str(ROOT / 'scripts' / (self.name + '.py')),
                *(arg.format(**values) for arg in self.arguments)]


def check(name, layer, arguments, timeout, prerequisites, triggers,
          output='temporary directory', serial=False):
    return Check(name, layer, arguments, timeout, prerequisites,
                 ('scripts/' + name + '.py', *triggers), output, serial)


# Register every new check and all its covered inputs here; this is the coverage source of truth.
CHECKS = (
    check('release_line_checks', 'fast', (), 60, (), ('config/beta-only-paths.txt', 'config/release.xcconfig', 'Tivano/', 'scripts/'), 'none (read-only)'),
    check('workspace_ledger_checks', 'fast', (), 240, SWIFT,
          ('scripts/library_split_checks.py', 'Tivano/Core/Models/Workspace.swift', 'Tivano/Core/Models/Chimera.swift',
           'Tivano/Services/Store/WorkspaceLedgerStore.swift')),
    check('workspace_engine_checks', 'fast', (), 180, SWIFT,
          ('scripts/library_split_checks.py', 'Tivano/Core/Models/Workspace.swift',
           'Tivano/Core/Models/WorkspaceRules.swift', 'Tivano/Core/Models/WorkspacePrompts.swift',
           'Tivano/Core/Models/Chimera.swift', *paths(SUPPORT, 'JSONValue.swift PathIdentity.swift'))),
    check('workspace_tools_checks', 'fast', (), 120, SWIFT,
          (*paths(SUPPORT, 'JSONValue.swift'), *paths(MODELS, 'Workspace.swift RemoteMCP.swift'),
           'Tivano/Services/RemoteMCP/RemoteMCPHTTPServer.swift',
           'Tivano/Services/Workspace/WorkspaceToolCatalog.swift', 'Tivano/Services/Workspace/WorkspaceToolServer.swift')),
    check('workspace_landing_checks', 'fast', (), 240, (*SWIFT, 'git'),
          ('Tivano/Services/Git/WorkspaceLanding.swift', 'Tivano/Services/Git/Git.swift',
           'Tivano/Services/Git/WorkingTreeWatch.swift',
           'Tivano/Core/Support/PathIdentity.swift', 'Tivano/Core/Support/SharedLibraryLease.swift')),
    check('tivano_logic_tests', 'fast', (), 600, SWIFT,
          ('Tests/TivanoLogicTests/', 'Tivano/Core/', 'Tivano/Services/'),
          'shared incremental logic-test DerivedData', serial=True),
    check('claude_usage_checks', 'fast', (), 300, SWIFT,
          (*paths(PROVIDERS, 'PlanLimits.swift ClaudeAccountCredentials.swift'),
           *paths(SUPPORT, 'JSONValue.swift ISO8601.swift'), *DOMAIN)),
    check('plan_limits_remaining_checks', 'fast', (), 120, SWIFT,
          (*paths(PROVIDERS, 'PlanLimits.swift AntigravitySession.swift ZaiAPI.swift'),
           *paths(SUPPORT, 'JSONValue.swift ISO8601.swift'),
           'Tivano/App/Views/Usage/UsageViews.swift',
           'Tivano/Resources/Localizable.xcstrings')),
    check('claude_launch_args_checks', 'fast', (), 120, SWIFT,
          (*paths(PROVIDERS, 'ClaudeSession.swift'), *paths(SUPPORT, 'JSONValue.swift')), 'temporary directory'),
    check('claude_catalog_checks', 'fast', (), 120, SWIFT,
          (*paths(SUPPORT, 'JSONValue.swift StdioFramer.swift StreamCoalescing.swift StdioProcess.swift'),
           *paths(PROVIDERS, 'ClaudeSession.swift ClaudeSession+Catalog.swift SessionSupport.swift ProviderRegistry.swift'),
           'Tivano/App/Views/Composer/EffortSlider.swift')),
    check('claude_stream_liveness_checks', 'fast', (), 120, SWIFT,
          (*paths(SUPPORT, 'JSONValue.swift StdioFramer.swift StreamCoalescing.swift StdioProcess.swift'),
           *paths(PROVIDERS, 'ProviderSession.swift ClaudeSession.swift'),
           'Tivano/App/Runtime/ThreadRuntime.swift',
           'Tivano/App/Runtime/ThreadRuntime+Hydra.swift',
           'Tivano/App/AppModel+Hydra.swift',
           'Tivano/App/Control/EphemeralAgentRunner.swift',
           'Tivano/App/Views/Chat/HydraReportsPopover.swift',
           'Tivano/Resources/Localizable.xcstrings'),
          'temporary directory'),
    check('claude_permission_checks', 'fast', (), 120, SWIFT,
          (*paths(SUPPORT, 'JSONValue.swift StdioFramer.swift StreamCoalescing.swift StdioProcess.swift'),
           *paths(PROVIDERS, 'ClaudeSession.swift')),
          'temporary directory'),
    check('activity_audit_checks', 'fast', (), 240, SWIFT,
          (*DOMAIN, 'Tivano/App/AppModel.swift', 'Tivano/App/Runtime/ThreadRuntime.swift',
           'Tivano/App/Runtime/ThreadRuntime+HydraTurns.swift',
           'Tivano/App/Runtime/VoiceController.swift', 'Tivano/Core/Models/Voice.swift')),
    check('standalone_task_checks', 'fast', (), 300, SWIFT, TASK_SOURCES),
    check('runtime_audit_checks', 'fast', (), 360, SWIFT,
          (*paths(PROVIDERS, 'ACPSession.swift ACPSession+MiniMax.swift PiRPCSession.swift PiSession.swift OmpSession.swift ClaudeSession.swift '
                  'CopilotSession.swift'),
           'runtime/tivano-code/src/mcp.ts',
           'Tivano/Core/Support/JSONValue.swift', 'Tivano/Services/MCP/MCPHub.swift',
           'Tivano/App/AppModel.swift', 'Tivano/App/AppModel+Hydra.swift',
           'Tivano/App/Runtime/ThreadRuntime.swift')),
    check('sse_framing_checks', 'fast', (), 480, SWIFT,
          (*paths(SUPPORT, 'SSEByteFramer.swift'),
           'Tivano/Services/MCP/MCPWire.swift', 'Tivano/Services/MCP/MCPProxy.swift')),
    check('claude_accounts_checks', 'fast', (), 600, SWIFT,
          (*DOMAIN, *paths(PROVIDERS, 'ClaudeAccountCredentials.swift ProviderRegistry.swift '
                           'ProviderRegistry+CLIUpdates.swift ExternalAccountFingerprint.swift'),
           *paths(SUPPORT, 'JSONValue.swift'), *paths(MODELS, 'Provider.swift'))),
    check('timeline_performance_checks', 'fast', (), 300, SWIFT,
          ('Tivano/App/Views/Chat/ThreadTimeline.swift', 'Tivano/App/Views/Chat/FrontMonitor.swift'),
          'build.noindex/timeline-performance-checks', serial=True),
    check('workspace_recovery_checks', 'fast', ('{out}',), 2100, SWIFT,
          (*DOMAIN, *TASK_SOURCES, 'scripts/fixtures/workspace_recovery/'), 'fresh external directory'),
    check('local_control_domain_checks', 'fast', ('{out}',), 600, (*SWIFT, 'arm64'),
          ('scripts/fixtures/local_control/', 'Tivano/App/AppModel.swift',
           'Tivano/App/Control/AppControlService.swift', 'Tivano/App/Control/AppControlService+Draft.swift',
           'Tivano/App/Runtime/ThreadRuntime.swift',
           'Tivano/App/AppSettings.swift', 'Tivano/App/AppUpdater.swift',
           'Tivano/App/AppModel+Hydra.swift', 'Tivano/App/Runtime/ControlFailureClassifier.swift',
           *paths(MODELS, 'LocalControl.swift Library.swift ThreadBranch.swift ProviderAccount.swift Chimera.swift Hydra.swift Hydra2.swift'),
           *paths(SUPPORT, 'Coding.swift StoragePaths.swift Text.swift'),
           *paths(PROVIDERS, 'ClaudeAccountCredentials.swift PlanLimits.swift'),
           'Tivano/Services/Control/ControlLedger.swift'),
          'fresh external directory'),
    check('localization_format_checks', 'fast', (), 240, (),
          ('Tivano/Resources/Localizable.xcstrings',), 'none (read-only)'),
    check('known_regions_checks', 'fast', (), 60, (),
          ('project.yml', 'Tivano.xcodeproj/project.pbxproj',
           'Tivano/Resources/Localizable.xcstrings',
           'scripts/xcodegen_generate.py', 'scripts/release.sh',
           'scripts/product_captures.py'),
          'none (read-only)'),
    check('legacy_macos_checks', 'fast', (), 60, (),
          ('project.yml', 'Tivano.xcodeproj/project.pbxproj', 'Tivano/'),
          'none (read-only)'),
    check('binding_removal_checks', 'fast', (), 60, (), ('Tivano/',), 'none (read-only)'),
    check('cursor_stack_checks', 'fast', (), 60, (), ('Tivano/',), 'none (read-only)'),
    check('host_nesting_checks', 'fast', (), 60, (), ('Tivano/',), 'none (read-only)'),
    check('chrome_badge_checks', 'fast', (), 60, (),
          ('Tivano/App/Views/Chat/ChatView.swift',
           'Tivano/App/Views/Chat/HydraButton.swift',
           'Tivano/App/Views/RootView.swift',
           'Tivano/App/Views/Settings/AboutUpdateViews.swift'),
          'none (read-only)'),
    check('switch_latency_checks', 'fast', (), 60, (), ('Tivano/',), 'none (read-only)'),
    check('switch_column_checks', 'fast', (), 60, (),
          ('Tivano/App/Window/WindowManager.swift',
           'Tivano/App/Views/RootView.swift',
           'Tivano/App/AppModel.swift',
           'Tivano/App/AppModel+Prebuild.swift',
           'Tivano/UI/Chrome/WindowChrome.swift',
           'Tivano/UI/Common/ChatColumnGlide.swift',
           'Tivano/App/FloatingOrb/FloatingOrbPodView.swift',
           'Tivano/App/AppCommands.swift',
           'Tivano/App/Views/Composer/ComposerView.swift',
           'Tivano/App/Runtime/ThreadRuntime.swift',
           'Tivano/App/Views/Chat/ThreadTimeline.swift',
           'Tivano/App/Views/Chat/HydraPanel.swift',
           'scripts/switch_column_checks.py'),
          'none (read-only)'),
    check('archive_search_checks', 'fast', (), 180, SWIFT,
          ('Tivano/App/Views/Settings/ArchiveSearchText.swift',
           'Tivano/App/Views/Settings/StorageArchivedChats.swift',
           'Tivano/App/Views/Palette/CommandPalette.swift',
           'scripts/archive_search_checks.py'), 'temporary files'),
    check('python_compat_checks', 'fast', (), 60, (), ('scripts/',), 'none (read-only)'),
    check('hydra_idle_checks', 'fast', (), 60, (),
          (*paths(PROVIDERS, 'ACPCapabilities.swift ACPSession.swift ACPSession+Antigravity.swift'),
           'Tivano/App/AppModel+Hydra.swift'), 'none (read-only)'),
    check('hydra_admission_checks', 'fast', (), 120, SWIFT,
          ('Tivano/Core/Support/ProcessLimits.swift',
           'Tivano/App/Runtime/HydraAdmission.swift',
           'Tivano/App/Runtime/ThreadRuntime.swift',
           'Tivano/App/Runtime/ThreadRuntime+Hydra.swift',
           'Tivano/App/Runtime/ThreadRuntime+StreamLoad.swift',
           'Tivano/Core/Models/Hydra.swift',
           'Tivano/App/Views/Chat/HydraPanel.swift',
           'Tivano/App/Views/Chat/ThreadTimeline.swift',
           'Tivano/App/Views/Chat/TimelineRows.swift',
           'scripts/fixtures/hydra_admission/AdmissionHarness.swift')),
    check('app_model_scaling_checks', 'fast', (), 60, (),
          ('Tivano/App/AppModel.swift', 'Tivano/Resources/Localizable.xcstrings'), 'none (read-only)'),
    check('stream_coalescing_checks', 'fast', (), 120, SWIFT,
          ('scripts/fixtures/stream_coalescing/CoalescingHarness.swift',
           *paths(SUPPORT, 'StdioProcess.swift StdioFramer.swift JSONValue.swift StreamCoalescing.swift JSONRPC.swift'),
           *paths(PROVIDERS, 'ACPSession.swift CodexSession.swift ClaudeSession.swift'))),
    check('hydra_lifecycle_scaling_checks', 'fast', (), 60, (),
          ('Tivano/App/AppModel+Hydra.swift',
           'Tivano/App/Views/Chat/ThreadTimeline.swift',
           'Tivano/UI/Markdown/LinkParagraphView.swift',
           'Tivano/UI/Markdown/MarkdownView.swift'),
          'none (read-only)'),
    check('background_task_checks', 'fast', (), 60, (),
          ('Tivano/App/AppModel.swift', 'Tivano/App/Runtime/ThreadRuntime.swift',
           'Tivano/Services/Providers/ClaudeSession.swift',
           'Tivano/Resources/Localizable.xcstrings'), 'none (read-only)'),
    check('antigravity_effort_checks', 'fast', (), 60, SWIFT,
          (*paths(PROVIDERS, 'ACPCapabilities.swift ACPSession.swift ACPSession+Antigravity.swift AntigravitySession.swift ProviderRegistry.swift'),
           'Tivano/App/Runtime/ThreadRuntime.swift'), 'none (read-only)'),
    check('antigravity_mode_checks', 'fast', (), 60, SWIFT,
          (*paths(PROVIDERS, 'ACPCapabilities.swift ACPSession.swift ACPSession+Antigravity.swift AntigravitySession.swift'),), 'none (read-only)'),
    check('antigravity_result_checks', 'fast', (), 60, SWIFT,
          (*paths(PROVIDERS, 'ACPCapabilities.swift ACPSession.swift ACPSession+Antigravity.swift AntigravitySession.swift'),
           'Tivano/App/Views/Chat/TimelineRows.swift',
           'Tivano/Resources/Localizable.xcstrings'), 'none (read-only)'),
    check('antigravity_retry_status_checks', 'fast', (), 60, (),
          (*paths(PROVIDERS, 'ACPCapabilities.swift ACPSession.swift ACPSession+Antigravity.swift AntigravitySession.swift'),
           'Tivano/App/Runtime/ThreadRuntime.swift',
           'Tivano/Resources/Localizable.xcstrings'), 'none (read-only)'),
    check('antigravity_acp_checks', 'fast', (), 60, (),
          (*paths(PROVIDERS, 'ACPCapabilities.swift ACPSession.swift ACPSession+Antigravity.swift AntigravitySession.swift'),
           'Tivano/App/Runtime/ThreadRuntime.swift',
           'Tivano/App/Control/EphemeralAgentRunner.swift',
           'Tivano/Core/Models/Provider.swift',
           'Tivano/Resources/Localizable.xcstrings'), 'none (read-only)'),
    check('acp_permission_checks', 'fast', (), 60, SWIFT,
          (*paths(PROVIDERS, 'ACPCapabilities.swift ACPSession.swift'),
           'Tivano/Core/Support/ShellReadOnlyApproval.swift',
           'Tivano/App/Control/EphemeralAgentRunner.swift'), 'none (read-only)'),
    check('ephemeral_agent_checks', 'fast', (), 120, SWIFT,
          ('Tivano/Core/Models/LocalControl.swift',
           'Tivano/Core/Support/PathIdentity.swift',
           'Tivano/Core/Support/Coding.swift',
           'Tivano/Core/Support/Text.swift',
           'Tivano/Core/Models/BYOKConfig.swift',
           'Tivano/Core/Models/Provider.swift',
           'Tivano/Services/Store/Storage.swift',
           'Tivano/App/AppModel.swift',
           'Tivano/App/Control/AppControlService.swift',
           'Tivano/App/Control/EphemeralAgentRunner.swift',
           'Tivano/App/Control/EphemeralAgentRunner+Media.swift',
           *paths(PROVIDERS, 'TivanoCode/GeminiFiles.swift TivanoCode/WireModelList.swift'),
           'TivanoCLI/main.swift',
           *paths(PROVIDERS, 'ProviderSession.swift ACPSession.swift ClaudeSession.swift '
                  'CodexSession.swift TivanoCode/TivanoCodeSession.swift '
                  'CopilotSession.swift OmpSession.swift PiSession.swift')),
          'none (read-only)'),
    check('pi_catalog_checks', 'fast', (), 60, (), (*paths(PROVIDERS, 'PiCLI.swift PiCLISupport.swift'),), 'none (read-only)'),
    check('pi_usage_checks', 'fast', (), 120, ('node',),
          (*paths(PROVIDERS, 'PiUsageExtension.swift ExternalPiSession.swift PiCLI.swift PiSession.swift PiRPCSession.swift ProviderSession.swift'),
           'Tivano/App/Runtime/ThreadRuntime.swift',
           'Tivano/App/Control/EphemeralAgentRunner.swift',
           'Tivano/App/Views/Usage/UsagePanel.swift',
           'Tivano/App/Views/Usage/UsageViews.swift',
           'Tivano/App/Views/Composer/ComposerView.swift',
           'Tivano/Resources/Localizable.xcstrings'),
          'none (read-only)'),
    check('upstream_channel_checks', 'fast', (), 60, (), (*paths(PROVIDERS, 'CLIUpdates.swift ACPSession.swift PiSession.swift PiRPCSession.swift'),), 'none (read-only)'),
    check('grok_build_checks', 'fast', (), 120, SWIFT,
          (*paths(PROVIDERS, 'CLIUpdates.swift ProviderRegistry.swift'),
           'Tivano/App/AppSettings.swift', 'Tivano/Core/Models/Provider.swift'), 'none (read-only)'),
    check('dsh_patch_checks', 'fast', (), 60, (), (*paths(PROVIDERS, 'DshPatches.swift DshMarketplaceBootstrap.swift ACPSession.swift'),), 'none (read-only)'),
    check('codex_protocol_checks', 'fast', (), 60, (), (*paths(PROVIDERS, 'CodexSession.swift'),), 'none (read-only)'),
    check('codex_one_shot_checks', 'fast', (), 60, (), (*paths(PROVIDERS, 'CodexSession.swift TextGeneration.swift'),), 'none (read-only)'),
    check('one_shot_usage_checks', 'fast', (), 180, SWIFT, (*paths(PROVIDERS, 'OneShotUsageLedger.swift TextGeneration.swift'), *paths(SUPPORT, 'StoragePaths.swift Shell.swift'))),
    check('text_generation_cli_checks', 'fast', (), 60, (), (*paths(PROVIDERS, 'TextGeneration.swift ProviderRegistry.swift AntigravitySession.swift'),), 'none (read-only)'),
    check('zcode_protocol_checks', 'fast', (), 60, (), (*paths(PROVIDERS, 'ZCodeCLI.swift ZCodeSession.swift'),), 'none (read-only)'),
    check('zai_model_checks', 'fast', (), 60, (), (*paths(PROVIDERS, 'ZaiAPI.swift TivanoCode/BYOKCatalog.swift'),), 'none (read-only)'),
    check('meta_model_checks', 'fast', (), 60, (), (*paths(PROVIDERS, 'MetaAPI.swift TivanoCode/BYOKCatalog.swift'),), 'none (read-only)'),
    check('turn_continue_checks', 'fast', (), 60, (), ('Tivano/App/Runtime/ThreadRuntime.swift', 'Tivano/App/Runtime/AutoContinue.swift', 'Tivano/App/Views/Chat/TimelineRows.swift', 'Tivano/App/Views/Chat/ThreadTimeline.swift', 'Tivano/Resources/Localizable.xcstrings'), 'none (read-only)'),
    check('hydra_head_retry_checks', 'fast', (), 60, (),
          ('Tivano/App/AppModel+Hydra.swift', 'Tivano/App/AppModel+Hydra2.swift',
           'Tivano/App/Views/Chat/HydraPanel.swift', 'Tivano/App/Runtime/ThreadRuntime.swift',
           'Tivano/Core/Models/Hydra.swift', 'Tivano/Core/Models/HydraPrompts+V2.swift'),
          'none (read-only)'),
    check('hydra_job_lifecycle_checks', 'fast', (), 60, (),
          ('Tivano/App/Runtime/ThreadRuntime.swift', 'Tivano/App/Runtime/ThreadRuntime+Hydra.swift',
           'Tivano/App/Runtime/ThreadRuntime+HydraTurns.swift', 'Tivano/App/Runtime/ThreadRuntime+HydraClaims.swift',
           'Tivano/App/AppModel+Hydra.swift', 'Tivano/App/AppModel+Hydra2.swift',
           'Tivano/App/AppModel+HydraReview.swift', 'Tivano/Core/Models/HydraPrompts+V2.swift'),
          'none (read-only)'),
    check('history_partial_load_checks', 'fast', (), 360, SWIFT,
          ('Tivano/App/Runtime/ThreadRuntime.swift', 'Tivano/App/Runtime/ThreadRuntime+HistoryGuard.swift',
           'Tivano/Services/Store/Storage.swift', 'Tivano/Services/Store/ControlHistoryReader.swift',
           'Tivano/Services/Store/ThreadSearchIndex.swift', 'Tivano/Services/Store/DocumentPrefetch.swift',
           'Tivano/Core')),
    check('hydra_round_budget_checks', 'fast', (), 120, SWIFT,
          ('Tivano/Core/Models/Hydra.swift',
           'Tivano/Core/Models/HydraFileClaims.swift',
           'Tivano/Core/Support/PathIdentity.swift',
           'Tivano/App/Runtime/ThreadRuntime+HydraClaims.swift',
           'Tivano/Core/Models/HydraPrompts+V2.swift',
           'Tivano/App/Runtime/ThreadRuntime.swift',
           'Tivano/App/Runtime/ThreadRuntime+Hydra.swift',
           'Tivano/App/Runtime/AutoContinue.swift',
           'Tivano/Core/Models/Timeline.swift',
           'Tivano/App/AppModel+Hydra.swift',
           'Tivano/App/AppModel+Hydra2.swift',
           'Tivano/App/AppModel+HydraBackup.swift',
           'Tivano/Resources/Localizable.xcstrings',
           'scripts/hydra_round_budget_checks.py'),
          'none (read-only)'),
    check('first_send_checks', 'fast', (), 60, (),
          ('Tivano/App/Runtime/ThreadRuntime.swift', 'Tivano/App/Runtime/ThreadRuntime+Submission.swift',
           'Tivano/App/Views/Chat/ThreadTimeline.swift', 'Tivano/App/AppModel.swift',
           'Tivano/App/Views/Composer/ComposerView.swift'),
          'none (read-only)'),
    check('sidebar_visibility_checks', 'fast', (), 60, (),
          ('Tivano/App/Views/RootView.swift',
           'Tivano/App/Views/Sidebar/SidebarView.swift',
           'Tivano/UI/Common/HydraGlyph.swift',
           'Tivano/UI/Common/WorkingIndicators.swift',
           'Tivano/App/Views/Composer/UsageLimitTab.swift'),
          'none (read-only)'),
    check('settings_performance_checks', 'fast', (), 60, (),
          ('Tivano/App/Views/Settings/ConversationSettingsPage.swift',
           'Tivano/App/Runtime/CodexVoicePreview.swift',
           'Tivano/App/Views/Settings/ChimeraPresetsSection.swift',
           'Tivano/App/Views/Settings/SettingsView.swift',
           'Tivano/App/Views/Settings/AppearanceSettingsPage.swift',
           'Tivano/App/Views/Composer/ModelTeamList.swift'),
          'none (read-only)'),
    check('view_closure_leak_checks', 'fast', (), 60, (),
          ('Tivano/App/', 'Tivano/UI/', 'scripts/view_closure_leak_checks.py'), 'none (read-only)'),
    check('cache_cost_checks', 'fast', (), 60, (),
          (*paths('Tivano/UI/Markdown/', 'MarkdownView.swift ProseRunView.swift LinkParagraphView.swift MarkdownTableLayout.swift'),
           'Tivano/Core/Support/RecentCache.swift', 'Tivano/Core/Support/ThumbnailCache.swift',
           'Tivano/Core/Models/Hydra2.swift',
           'Tivano/Services/Store/DocumentPrefetch.swift', 'Tivano/Services/Store/ThreadSearchIndex.swift',
           'Tivano/App/Views/Chat/TimelineRows.swift',
           'Tivano/App/Views/Composer/ComposerView.swift', 'Tivano/App/Views/Composer/ComposerTextView.swift',
           'Tivano/UI/Common/AttachmentPreview.swift', 'scripts/cache_cost_checks.py'), 'none (read-only)'),
    check('column_focus_checks', 'fast', (), 60, (),
          ('Tivano/UI/Common/ChatColumnVisibility.swift',
           'Tivano/App/Views/Composer/ComposerTextView.swift',
           'Tivano/App/Views/Composer/ComposerView.swift'),
          'none (read-only)'),
    check('composer_warm_checks', 'fast', (), 60, (),
          ('Tivano/App/Runtime/ThreadRuntime.swift',
           'Tivano/App/AppModel+WarmupDeferral.swift',
           'Tivano/App/AppModel.swift',
           'Tivano/UI/Chrome/Chrome.swift'),
          'none (read-only)'),
    check('stream_parse_checks', 'fast', (), 60, (),
          ('Tivano/App/Views/Chat/TimelineMinimap.swift',
           'Tivano/App/Views/Chat/TimelineRows.swift',
           'Tivano/Core/Models/Hydra2.swift',
           'Tivano/App/AppModel+Hydra.swift'),
          'none (read-only)'),
    check('sidebar_performance_checks', 'fast', (), 60, (),
          ('Tivano/App/Views/Sidebar/SidebarView.swift',
           'Tivano/UI/Common/HydraGlyph.swift',
           'Tivano/App/Runtime/ThreadRuntime.swift',
           'Tivano/App/AppModel.swift'),
          'none (read-only)'),
    check('sidebar_magnifier_checks', 'fast', (), 120, SWIFT,
          ('Tivano/App/Views/Sidebar/SidebarMagnifier.swift',
           'Tivano/App/Views/Sidebar/SidebarView.swift',
           'Tivano/Core/Support/ObservedValue.swift')),
    check('floating_panel_checks', 'fast', (), 60, (),
          ('Tivano/App/Views/Chat/ThreadTimeline.swift',
           'Tivano/App/Views/Chat/SubagentPanel.swift',
           'Tivano/App/Views/Chat/UtilityChestPanel.swift',
           'Tivano/App/AppSettings.swift',
           'Tivano/App/AppModel.swift',
           'Tivano/App/AppModel+Hydra.swift',
           'Tivano/App/Views/Chat/ChatView.swift',
           'Tivano/App/Runtime/ThreadRuntime.swift',
           'Tivano/App/Views/Chat/HydraProgressBar.swift',
           'Tivano/App/Views/Chat/ActivityTree.swift',
           'Tivano/App/Views/Chat/TimelineRows.swift',
           'Tivano/App/Views/Chat/HydraPanel.swift',
           'Tivano/App/Views/Chat/HydraButton.swift',
           'Tivano/App/Views/Settings/HydraSettingsPage.swift',
           'Tivano/App/AppModel+Weather.swift',
           'Tivano/App/Views/Composer/ComposerView.swift',
           'scripts/floating_panel_checks.py'),
          'none (read-only)'),
    check('floating_chat_orb_checks', 'fast', (), 360, SWIFT,
          ('Tivano/UI/FloatingOrb/', 'Tivano/App/FloatingOrb/',
           'Tivano/App/Views/Settings/FloatingOrbSettingsSection.swift',
           'Tivano/App/Views/Settings/ConversationSettingsPage.swift',
           'Tivano/App/AppModel.swift',
           'Tivano/App/AppSettings.swift',
           'Tivano/App/AppDelegate.swift',
           'Tivano/App/Window/DCDisplayCycleGuardedWindow.h',
           'Tivano/App/Window/DCDisplayCycleGuardedWindow.m',
           'Tivano/Resources/Localizable.xcstrings')),
    check('markdown_link_checks', 'fast', (), 240, SWIFT,
          ('Tivano/UI/Markdown/MarkdownLinkTarget.swift',
           'Tivano/UI/Markdown/MarkdownView.swift',
           'Tivano/UI/Markdown/LinkParagraphView.swift',
           'Tivano/UI/Markdown/ProseRunView.swift',
           'Tivano/UI/Markdown/LinkPopover.swift',
           'scripts/markdown_link_checks.py')),
    check('file_mention_checks', 'fast', (), 240, SWIFT,
          ('Tivano/Core/Support/FileMentions.swift',
           'Tivano/App/Views/Composer/FileMentionText.swift',
           'Tivano/App/Views/Composer/ComposerTextView.swift',
           'Tivano/App/Views/Composer/ComposerView.swift',
           'Tivano/UI/Chrome/Popovers.swift')),
    check('composer_typing_checks', 'fast', (), 60, (),
          ('Tivano/App/Views/Composer/ComposerTextView.swift',),
          'none (read-only)'),
    check('composer_delete_jitter_checks', 'fast', (), 120, SWIFT,
          ('Tivano/App/Views/Composer/ComposerTextView.swift',
           'Tivano/App/Views/Composer/ComposerView.swift',
           'Tivano/App/QuickChat/QuickChatView.swift',
           'Tivano/App/Views/Composer/PromptEditor.swift')),
    check('composer_ime_preview_checks', 'fast', (), 120, SWIFT,
          ('Tivano/App/Views/Composer/ComposerTextView.swift',
           'Tivano/App/Views/Composer/ComposerView.swift',
           'Tivano/App/QuickChat/QuickChatView.swift',
           'Tivano/App/FloatingOrb/FloatingOrbPodView.swift',
           'Tivano/App/Views/Composer/PromptEditor.swift',
           'Tivano/App/Views/Chat/MessageEditor.swift',
           'Tivano/App/Views/Composer/FollowUpEditor.swift',
           'Tivano/App/AppCommands.swift',
           'Tivano/App/Views/Chat/TimelineRows.swift',
           'Tivano/App/Views/Chat/ThreadTimeline.swift',
           'scripts/composer_ime_preview_checks.py')),
    check('unified_context_checks', 'fast', (), 240, SWIFT,
          ('Tivano/Core/Support/FileMentions.swift',
           'Tivano/Core/Support/StoragePaths.swift',
           'Tivano/Core/Models/ThreadReferenceSnapshot.swift',
           'Tivano/Services/Store/Storage.swift',
           'Tivano/Services/Providers/ProviderSession.swift',
           'runtime/tivano-code/src/gate.ts',
           'Tivano/Services/Providers/TivanoCode/TivanoCodeSession.swift',
           'runtime/tivano-code/src/mcp.ts',
           'Tivano/Services/Providers/CopilotSession.swift',
           'Tivano/App/Views/Composer/FileMentionText.swift',
           'Tivano/App/Views/Composer/ComposerTextView.swift',
           'Tivano/App/Views/Composer/ComposerContextPopover.swift',
           'Tivano/App/Views/Composer/ComposerView.swift',
           'Tivano/App/QuickChat/QuickChatPanel.swift',
           'Tivano/App/QuickChat/QuickChatView.swift',
           'Tivano/App/Runtime/ThreadRuntime.swift',
           'Tivano/App/Runtime/ThreadRuntime+ContextRefs.swift',
           'Tivano/App/Views/Chat/TimelineRows.swift')),
    check('markdown_typography_checks', 'fast', (), 120, SWIFT,
          ('Tivano/UI/Theme/TypeScale.swift',
           'Tivano/UI/Markdown/MarkdownView.swift',
           'Tivano/UI/Markdown/ProseRunView.swift',
           'Tivano/UI/Markdown/LinkParagraphView.swift',
           'Tivano/App/Views/Chat/TimelineRows.swift')),
    check('markdown_stream_render_checks', 'fast', (), 300, SWIFT,
          ('Tivano/Core/', 'Tivano/UI/', 'scripts/fixtures/markdown_stream_render/')),
    check('index_shadow_checks', 'fast', (), 60, (), ('Tivano/',), 'none (read-only)'),
    check('markdown_table_checks', 'fast', (), 120, SWIFT,
          ('Tivano/UI/Markdown/MarkdownParser.swift',
           'Tivano/UI/Markdown/MarkdownTableLayout.swift',
           'Tivano/UI/Markdown/MarkdownView.swift')),
    check('weather_snapshot_checks', 'fast', (), 60, (),
          ('Tivano/App/AppModel+Weather.swift',
           'Tivano/App/Views/Layout/GlobalWeatherLayer.swift',
           'Tivano/App/Views/Sidebar/SidebarPorthole.swift'),
          'none (read-only)'),
    check('weather_window_checks', 'fast', (), 120, SWIFT,
          ('Tivano/Core/Models/HeroWeather.swift',
           'Tivano/Core/Models/ThreadActivityStatus.swift',
           'Tivano/Core/Models/Timeline.swift',
           'Tivano/App/AppModel+Weather.swift',
           'Tivano/App/Views/Layout/GlobalWeatherLayer.swift',
           'Tivano/UI/Common/WeatherCanvas.swift',
           'Tivano/UI/Theme/ThemeStyle.swift',
           'Tivano/App/AppSettings.swift')),
    check('app_icon_choice_checks', 'fast', (), 120, SWIFT,
          ('Tivano/App/AppIconManager.swift',
           'Tivano/App/AppDelegate.swift',
           'Tivano/UI/Theme/AppIconChoice.swift',
           'Tivano/UI/Theme/ThemeStyle.swift',
           'Tivano/App/AppSettings.swift',
           'scripts/generate_dev_icon.swift',
           'Tivano/Resources/Assets.xcassets/AppIcon.appiconset/',
           'Tivano/Resources/Assets.xcassets/AppIconDev.appiconset/',
           'Tivano/Resources/Assets.xcassets/AppIconPreview.appiconset/',
           'Tivano/Resources/Assets.xcassets/AppIconChoiceLiquidGlass.imageset/',
           'Tivano/Resources/Assets.xcassets/AppIconChoiceTexture.imageset/',
           'Tivano/Resources/Assets.xcassets/AppIconChoiceCreation.imageset/')),
    check('ci_runner_checks', 'fast', (), 300, ('git',),
          ('scripts/thor_ci.py', 'scripts/ci_gate.py', 'scripts/verify.py'), 'temporary directory'),
    check('workspace_mode_checks', 'fast', (), 180, (*SWIFT, 'git'),
          ('Tivano/Core/Models/Provider.swift', 'Tivano/App/AppSettings.swift',
           'Tivano/App/AppModel.swift', 'Tivano/App/Runtime/ThreadRuntime.swift',
           'Tivano/Core/Support/PathIdentity.swift', 'Tivano/Services/Git/TouchedPaths.swift',
           'Tivano/Services/Git/Git.swift', 'Tivano/Core/Support/Shell.swift',
           'Tivano/App/QuickChat/QuickChatPanel.swift',
           'Tivano/App/Views/Settings/ConversationSettingsPage.swift',
           'Tivano/Resources/Localizable.xcstrings'),
          'temporary directory'),
    check('chimera_roles_checks', 'fast', (), 120, SWIFT,
          ('Tivano/Core/Models/Chimera.swift',
           'Tivano/Core/Models/Hydra.swift',
           'Tivano/Core/Models/HydraPrompts+V2.swift',
           'Tivano/App/AppSettings.swift',
           'Tivano/App/AppModel+Chimera.swift',
           'Tivano/App/AppModel+ChimeraSetup.swift',
           'Tivano/App/AppModel+Hydra.swift',
           'Tivano/App/AppModel+Hydra2.swift',
           'Tivano/App/Runtime/ThreadRuntime+Hydra.swift',
           'Tivano/App/Runtime/ThreadRuntime.swift')),
    check('thread_search_checks', 'fast', (), 240, SWIFT,
          ('Tivano/Core/Support/SearchTokenizer.swift',
           'Tivano/Services/Store/ThreadSearchIndex.swift',
           'Tivano/Services/Store/Storage.swift',
           'Tivano/Services/Store/LibraryPartitionStore.swift',
           'Tivano/Core/Models/Timeline.swift',
           'Tivano/App/Views/Palette/CommandPalette.swift',
           'Tivano/App/Views/Settings/StorageArchivedChats.swift')),
    check('git_scaling_checks', 'fast', (), 240, (*SWIFT, 'git'),
          ('Tivano/Services/Git/Git.swift', 'Tivano/Services/Git/WorkingTreeWatch.swift',
           'Tivano/Core/Support/PathIdentity.swift', 'Tivano/Core/Support/SharedLibraryLease.swift')),
    check('thread_cue_checks', 'fast', (), 180, SWIFT,
          ('Tivano/Core/Models/Timeline.swift',
           'Tivano/Core/Models/ThreadBranch.swift',
           'Tivano/Core/Models/Library.swift',
           'Tivano/Services/Store/Storage+ThreadCue.swift',
           'Tivano/Services/Providers/TextGeneration.swift',
           'Tivano/App/AppSettings.swift',
           'Tivano/App/Views/Settings/ConversationSettingsPage.swift',
           'Tivano/App/Views/Settings/SettingsView.swift',
           'Tivano/App/AppModel.swift',
           'Tivano/App/AppModel+Hydra2.swift',
           'Tivano/App/AppModel+ThreadCue.swift',
           'Tivano/App/Runtime/ThreadRuntime.swift',
           'Tivano/App/Runtime/ThreadRuntime+TextGeneration.swift',
           'Tivano/App/Runtime/ThreadRuntime+ThreadCue.swift',
           'Tivano/UI/Chrome/Chrome.swift',
           'Tivano/App/Views/Chat/ThreadCueViews.swift',
           'Tivano/App/Views/Chat/ChatView.swift',
           'Tivano/App/Views/Sidebar/SidebarView.swift',
           'Tivano/Resources/Localizable.xcstrings')),
    check('layer_boundary_checks', 'fast', (), 300, SWIFT,
          ('Tivano/Core/', 'Tivano/Services/', 'Tivano/UI/', 'project.yml'),
          'temporary directory', serial=True),
    check('fix_ledger_checks', 'fast', (), 60, ('git',),
          ('scripts/fix_ledger.py', 'AGENTS.md')),
    check('library_split_checks', 'fast', (), 180, SWIFT,
          ('Tivano/Services/Store/Storage.swift',
           'Tivano/Services/Store/DocumentPrefetch.swift',
           'Tivano/Services/Store/LibraryPartitionStore.swift',
           'Tivano/Services/Store/ControlHistoryReader.swift',
           'Tivano/Services/Store/ThreadSearchIndex.swift',
           'Tivano/Services/Store/HydraReportStore.swift',
           'Tivano/App/AppModel.swift',
           'Tivano/Core/Models/Library.swift',
           'Tivano/Core/Models/Provider.swift',
           'Tivano/Core/Models/Hydra.swift',
           'Tivano/Core/Models/Hydra2.swift',
           'Tivano/Core/Models/Timeline.swift',
           'Tivano/Core/Models/ThreadContinuation.swift',
           *paths(SUPPORT, 'Coding.swift ISO8601.swift StoragePaths.swift CaptureRun.swift SearchTokenizer.swift'))),
    check('hydra_report_store_checks', 'fast', (), 300, SWIFT,
          ('scripts/library_split_checks.py',
           'scripts/fixtures/hydra_reports/ReportStoreHarness.swift',
           *paths('Tivano/Services/Store/', 'Storage.swift LibraryPartitionStore.swift HydraReportStore.swift '
                  'ThreadSearchIndex.swift ControlHistoryReader.swift DocumentPrefetch.swift'),
           *paths(MODELS, 'Library.swift Hydra.swift Hydra2.swift Provider.swift Timeline.swift ThreadContinuation.swift'),
           *paths(SUPPORT, 'Coding.swift ISO8601.swift StoragePaths.swift CaptureRun.swift SearchTokenizer.swift'))),
    check('antigravity_check_negatives', 'fast', (), 120, SWIFT,
          ('scripts/antigravity_acp_checks.py',
           'scripts/antigravity_effort_checks.py',
           'scripts/antigravity_mode_checks.py',
           'scripts/antigravity_result_checks.py',
           'scripts/antigravity_retry_status_checks.py',
           'scripts/hydra_idle_checks.py',
           *paths(PROVIDERS, 'ACPCapabilities.swift ACPSession.swift ACPSession+Antigravity.swift AntigravitySession.swift ProviderRegistry.swift'),
           'Tivano/App/Runtime/ThreadRuntime.swift',
           'Tivano/App/AppModel+Hydra.swift',
           'Tivano/App/Control/EphemeralAgentRunner.swift',
           'Tivano/App/Views/Chat/TimelineRows.swift',
           'Tivano/Core/Models/Provider.swift',
           'Tivano/Resources/Localizable.xcstrings'), serial=True),
    check('voice_caption_checks', 'fast', (), 120, SWIFT, ('Tivano/App/Views/Voice/VoiceViews.swift', 'Tivano/Core/Models/Voice.swift')),
    check('code_hosts_checks', 'fast', (), 120, SWIFT,
          ('Tivano/Core/Models/CodeHost.swift',
           'Tivano/Core/Models/MergeRequestLink.swift',
           'Tivano/Core/Support/Text.swift',
           'Tivano/Services/Git/CodeHostCLI.swift',
           'Tivano/Services/Git/Git.swift',
           'Tivano/Services/Git/GitHubAPI.swift',
           'Tivano/App/CodeHostRegistry.swift',
           'Tivano/App/GitHubConnection.swift',
           'Tivano/App/Views/Settings/CodeHostsSection.swift',
           'Tivano/App/Views/Settings/ConnectionsSettingsPage.swift',
           'Tivano/Resources/Assets.xcassets/codehost-origin.imageset/Contents.json',
           'Tivano/Resources/Assets.xcassets/codehost-origin.imageset/codehost-origin.svg',
           'Tivano/Resources/Assets.xcassets/codehost-gitea.imageset/Contents.json',
           'Tivano/Resources/Assets.xcassets/codehost-gitea.imageset/codehost-gitea.svg')),
    check('token_usage_checks', 'fast', (), 120, SWIFT,
          ('Tivano/Core/Models/TokenUsage.swift',
           'Tivano/Core/Support/Formatting.swift',
           'Tivano/App/TokenUsage/TokenUsageModel.swift',
           'Tivano/App/Views/Settings/TokenUsageSettingsPage.swift',
           'Tivano/App/Views/Usage/TokenUsageFormatting.swift',
           'Tivano/Services/TokenUsage/TokenTakenSource.swift',
           'Tivano/Services/TokenUsage/TokenUsageCache.swift',
           'Tivano/Resources/Localizable.xcstrings')),
    check('acp_session_fix_checks', 'fast', (), 180, SWIFT,
          ('scripts/fixtures/acp_config_peer.py', 'Tivano/Core/Models/BYOKConfig.swift', *ACP_SOURCES)),
    check('turn_item_id_checks', 'fast', (), 180, SWIFT,
          ('Tivano/Core/Support/TurnItemIDResolver.swift',
           'Tivano/App/Runtime/ThreadRuntime.swift',
           'Tivano/App/Runtime/ThreadRuntime+TurnItemIDs.swift',
           'Tivano/Services/Providers/ACPSession.swift',
           'Tivano/Services/Providers/CopilotSession.swift',
           'Tivano/Services/Providers/ClaudeSession.swift',
           'Tivano/Services/Providers/OmpSession.swift',
           'scripts/turn_item_id_checks.py')),
    check('commandcode_acp_checks', 'fast', (), 180, SWIFT,
          ('scripts/fixtures/commandcode_acp_peer.py', 'Tivano/Core/Models/Provider.swift', *ACP_SOURCES),
          serial=True),
    check('provider_probe_checks', 'fast', (), 120, SWIFT,
          ('Tivano/Services/MCP/MCPProviderConfig.swift', 'Tivano/Services/MCP/MCPServerSnapshot.swift',
           'Tivano/Core/Models/MCP.swift', 'Tivano/Core/Support/JSONValue.swift',
           *paths(PROVIDERS, 'CopilotSession.swift ProviderRegistry.swift ExternalAccountFingerprint.swift ZCodeSession.swift ACPSession.swift '
                  'ProviderSession.swift SessionSupport.swift'),
           *paths('Tivano/Core/Support/', 'JSONRPC.swift StdioProcess.swift StreamCoalescing.swift StdioFramer.swift ISO8601.swift Text.swift Coding.swift'),
           *paths(MODELS, 'BYOKConfig.swift Provider.swift ProviderAccount.swift DshAgentMode.swift Voice.swift '
                  'Requests.swift TokenSpend.swift Timeline.swift'),
           'scripts/fixtures/fake_copilot_silent.py',
           'Tivano/App/Runtime/ThreadRuntime.swift')),
    check('provider_status_unity_checks', 'fast', (), 120, SWIFT,
          ('Tivano/Core/Models/Provider.swift',
           'Tivano/Core/Support/Shell.swift',
           'Tivano/Core/Support/JSONValue.swift',
           'Tivano/UI/Common/Components.swift',
           *paths(PROVIDERS, 'ProviderRegistry.swift ExternalAccountFingerprint.swift ProviderSession.swift '
                  'OpenAICompatibleAPI.swift TivanoCode/BYOKCatalog.swift '
                  'CopilotSession.swift CodexSession.swift OmpCLI.swift ZCodeCLI.swift DshCLI.swift '
                  'DshLogin.swift AntigravitySession.swift PiCLI.swift PiCLISupport.swift'),
           'Tivano/App/ProviderTerminalActions.swift',
           'Tivano/App/Views/Settings/SettingsView.swift',
           'Tivano/App/Views/RootView.swift',
           'Tivano/App/Views/Usage/UsageViews.swift',
           'Tivano/App/Views/Composer/EffortSlider.swift',
           'Tivano/App/AppModel.swift',
           'Tivano/App/AppModel+HydraPairs.swift',
           'Tivano/Resources/Localizable.xcstrings')),
    check('commandcode_billing_checks', 'fast', (), 120, SWIFT,
          ('Tivano/Services/Providers/CommandCodeAPI.swift', 'Tivano/Services/Providers/ProviderRegistry.swift')),
    check('preset_account_usage_checks', 'fast', (), 180, SWIFT,
          (*paths(MODELS, 'BYOKConfig.swift Provider.swift ProviderSettings.swift ZaiRegion.swift'),
           *paths(SUPPORT, 'Coding.swift JSONValue.swift Text.swift'),
           *paths(PROVIDERS, 'OpenAICompatibleAPI.swift ProviderSettings+PresetKey.swift PlanLimits.swift '
                  'ProviderCredits.swift ZaiAPI.swift DeepSeekAPI.swift ProviderRegistry.swift '
                  'TivanoCode/TivanoCodeSession.swift'),
           'Tivano/App/Runtime/AutoContinue.swift')),
    check('popover_chrome_checks', 'fast', (), 60, (),
          ('Tivano/App/Views/Composer/PromptEditor.swift', 'Tivano/App/Views/Sidebar/SidebarView.swift',
           'Tivano/App/Views/Composer/QuestionTab.swift', 'Tivano/App/Views/RootView.swift',
           'Tivano/App/Views/Diff/DiffInspector.swift', 'Tivano/UI/Chrome/Chrome+Diff.swift',
           'Tivano/UI/Common/Components.swift')),
    check('hydra_prompt_checks', 'fast', (), 120, SWIFT,
          (*paths(MODELS, 'Hydra.swift Hydra2.swift HydraPrompts+V2.swift HydraFileClaims.swift HydraDelegationStream.swift Chimera.swift'),
           *paths(SUPPORT, 'Coding.swift JSONValue.swift Formatting.swift PathIdentity.swift'),
           'Tivano/UI/Markdown/MarkdownParser.swift', 'Tivano/UI/Markdown/MarkdownView.swift', 'Tivano/UI/Markdown/MessageText.swift',
           'Tivano/App/Views/Chat/HydraButton.swift', 'Tivano/App/Runtime/ThreadRuntime.swift',
           'Tivano/Services/Providers/CodexSession.swift')),
    check('mcp_bridge_content_checks', 'fast', (), 60, ('macOS', '/usr/bin/osascript'),
          ('Tivano/Services/MCP/MCPBridgeSource.swift',)),
    check('mcp_proxy_port_checks', 'fast', (), 300, SWIFT,
          ('Tivano/Services/MCP/MCPProxy.swift', 'Tivano/Services/MCP/MCPStore.swift',
           'Tivano/Core/Support/SSEByteFramer.swift')),
    # Also scans every Swift file under Tivano/ for provider config files read back from disk.
    check('mcp_config_checks', 'fast', (), 180, SWIFT,
          ('Tivano/', 'Tivano/Core/Models/MCP.swift', 'Tivano/Core/Support/JSONValue.swift',
           *paths('Tivano/Services/MCP/', 'MCPServerSnapshot.swift MCPPaths.swift MCPProviderConfig.swift MCPStore.swift MCPHub.swift'),
           *paths(PROVIDERS, 'ACPSession.swift ClaudeSession.swift CodexSession.swift PiRPCSession.swift PiSession.swift OmpSession.swift'))),
    check('session_event_queue_checks', 'fast', (), 120, SWIFT,
          ('scripts/fixtures/event_flood_peer.py',
           *paths('Tivano/Core/Support/', 'StdioProcess.swift StreamCoalescing.swift StdioFramer.swift JSONValue.swift JSONRPC.swift'),
           *paths(PROVIDERS, 'ACPSession.swift CodexSession.swift'))),
    check('mcp_quit_cleanup_checks', 'fast', (), 120, SWIFT,
          ('scripts/fixtures/mcp_descendant_peer.py',
           'Tivano/Core/Support/StdioProcess.swift', 'Tivano/Core/Support/StreamCoalescing.swift', 'Tivano/Core/Support/StdioFramer.swift',
           'Tivano/Core/Support/JSONValue.swift', 'Tivano/Services/MCP/MCPHub.swift',
           'Tivano/App/AppDelegate.swift')),
    check('archive_request_checks', 'fast', (), 60, (),
          ('Tivano/App/AppModel.swift', 'Tivano/App/Views/Sidebar/SidebarView.swift',
           'Tivano/App/Runtime/ThreadRuntime.swift', 'Tivano/App/Runtime/ThreadRuntime+Submission.swift',
           'Tivano/App/Window/WindowManager.swift', 'Tivano/App/Captures/WebsiteCaptures.swift')),
    check('current_focus_checks', 'fast', (), 120, SWIFT,
          ('Tivano/Core/Models/CurrentFocus.swift',
           'Tivano/App/Views/Sidebar/FocusExpiryScheduler.swift',
           'Tivano/App/Views/Sidebar/SidebarView.swift',
           'Tivano/App/AppModel.swift',
           'Tivano/App/AppSettings.swift',
           'Tivano/App/AppCommands.swift',
           'Tivano/Resources/Localizable.xcstrings')),
    check('tivano_code_migration_checks', 'fast', (), 180, SWIFT,
          (*paths(MODELS, 'BYOKConfig.swift Provider.swift ProviderSettings.swift ModelFamilies.swift '
                  'Hydra.swift Chimera.swift Library.swift TokenSpend.swift ZaiRegion.swift'),
           *paths(SUPPORT, 'JSONValue.swift SSEByteFramer.swift'),
           *paths(PROVIDERS, 'APIKeychain.swift ProviderSettings+PresetKey.swift ProviderCredits.swift PlanLimits.swift ProviderRegistry.swift '
                  'OpenAICompatibleAPI.swift DeepSeekAPI.swift MetaAPI.swift ZaiAPI.swift '
                  'TivanoCode/WireModelList.swift TivanoCode/GeminiFiles.swift '
                  'TivanoCode/BYOKCatalog.swift TivanoCode/TivanoCodeSession.swift'),
           'Tivano/App/AppSettings.swift',
           'Tivano/App/Runtime/ThreadRuntime+TivanoCode.swift',
           'Tivano/App/Views/Settings/ProviderSelectionSection.swift',
           'Tivano/App/Views/Settings/TivanoCodeSettingsSection.swift')),
    check('tivano_code_presets_checks', 'fast', (), 180, SWIFT,
          (*paths(MODELS, 'BYOKConfig.swift Provider.swift ZaiRegion.swift'),
           *paths(SUPPORT, 'CaptureRun.swift Coding.swift JSONValue.swift SSEByteFramer.swift'),
           *paths(PROVIDERS, 'OpenAICompatibleAPI.swift DeepSeekAPI.swift MetaAPI.swift ZaiAPI.swift PlanLimits.swift ProviderCredits.swift '
                  'TivanoCode/WireModelList.swift TivanoCode/GeminiFiles.swift TivanoCode/BYOKCatalog.swift'),
           'Tivano/Services/Providers/ProviderRegistry.swift',
           'Tivano/App/AppModel.swift',
           'Tivano/App/AppSettings.swift',
           'Tivano/App/Views/Settings/TivanoCodeSettingsSection.swift',
           'Tivano/App/Views/Settings/SettingsView.swift',
           'Tivano/App/Views/Settings/ComboSettingsSection.swift',
           'Tivano/App/Views/Common/ChimeraPickPicker.swift',
           'Tivano/UI/Chrome/Chrome.swift',
           'Tivano/Resources/Localizable.xcstrings')),
    check('tivano_code_model_list_checks', 'fast', (), 240, SWIFT,
          (*paths(MODELS, 'BYOKConfig.swift Provider.swift ZaiRegion.swift'),
           *paths(SUPPORT, 'CaptureRun.swift Coding.swift JSONValue.swift SSEByteFramer.swift'),
           *paths(PROVIDERS, 'OpenAICompatibleAPI.swift DeepSeekAPI.swift MetaAPI.swift ZaiAPI.swift '
                  'PlanLimits.swift ProviderCredits.swift UsageLimitSignal.swift '
                  'TivanoCode/WireModelList.swift TivanoCode/GeminiFiles.swift TivanoCode/BYOKCatalog.swift'))),
    check('tivano_code_runtime_checks', 'fast', (), 600, ('macOS', 'arm64', 'bun'),
          ('runtime/tivano-code/package.json',
           'runtime/tivano-code/bun.lock',
           *paths('runtime/tivano-code/src/',
                  'main.ts protocol.ts host.ts session.ts models.ts extension.ts gate.ts '
                  'hashline.ts hashlineTools.ts '
                  'readOnlyCommands.ts search.ts guidance.ts wire.ts retry.ts mcp.ts hydra.ts jsonEvent.ts '
                  'todo.ts askUser.ts webSafety.ts webTools.ts codemode.ts assets.d.ts extensions/codemode/worker.ts'),
           'scripts/build_tivano_code_runtime.sh',
           'config/tivano-code-runtime.entitlements',
           'scripts/fixtures/tivano_code_runtime/fake_providers.py'), serial=True),
    check('tivano_code_session_checks', 'fast', (), 360, SWIFT,
          (*paths(PROVIDERS, 'PiRPCSession.swift PiSession.swift ProviderSession.swift SessionSupport.swift '
                  'TivanoCode/TivanoCodeSession.swift TivanoCode/TivanoCodeRuntimeHost.swift '
                  'TivanoCode/TivanoCodePiModels.swift TivanoCode/WireModelList.swift '
                  'TivanoCode/GeminiFiles.swift TivanoCode/BYOKCatalog.swift'),
           *paths(SUPPORT, 'JSONValue.swift Coding.swift RPCChannel.swift'),
           *paths(MODELS, 'Timeline.swift TokenSpend.swift BYOKConfig.swift'))),
    check('decision_model_checks', 'fast', (), 180, SWIFT,
          ('Tivano/Core/Support/SecretMask.swift',
           'Tivano/Core/Models/DecisionModel.swift',
           'Tivano/Services/Providers/DecisionClient.swift',
           'Tivano/Services/Providers/DecisionAssist.swift',
           'Tivano/App/AppSettings.swift',
           'Tivano/App/Views/Settings/ExperimentalSettingsPage.swift',
           'Tivano/App/Views/Settings/ExtensionsSettingsPage.swift',
           'Tivano/App/Views/Settings/SettingsView.swift',
           'Tivano/App/AppModel+HydraReview.swift',
           'Tivano/App/Runtime/ThreadRuntime+DecisionVisual.swift',
           'Tivano/Resources/Localizable.xcstrings',
           'scripts/decision_model_checks.py')),
    check('update_channel_checks', 'fast', (), 120, SWIFT,
          ('Tivano/App/UpdateChecker.swift',
           'Tivano/App/UpdateChannel+Display.swift',
           'Tivano/App/AppUpdater.swift',
           'Tivano/App/AppSettings.swift',
           'Tivano/App/AppIconManager.swift',
           'Tivano/App/WhatsNew.swift',
           'Tivano/App/Views/Settings/VersionSettingsPage.swift',
           'Tivano/Core/Support/CaptureRun.swift',
           'Tivano/Core/Support/ISO8601.swift',
           'Tivano/Resources/Localizable.xcstrings')),
    check('beta_release_scripts_checks', 'fast', (), 60, (),
          ('scripts/version.sh', 'scripts/set_version.py', 'scripts/build_number.py',
           'scripts/build_changelog.py', 'scripts/publish_release.sh', 'scripts/ship_preview.sh',
           'scripts/ship_beta.sh', '.githooks/pre-push'),
          'temporary directory'),
    check('build_number_checks', 'fast', (), 120, (),
          ('scripts/build_number.py', 'scripts/set_version.py', 'scripts/release.sh',
           'scripts/publish_release.sh', 'scripts/ship.sh', 'scripts/ship_beta.sh',
           'scripts/ship_preview.sh', 'scripts/release_credits.py'),
          'temporary directory'),
    check('provider_card_header_checks', 'fast', (), 60, (),
          ('Tivano/UI/Common/Components.swift',
           'Tivano/App/Views/Settings/SettingsView.swift',
           'Tivano/App/Views/Settings/TivanoCodeSettingsSection.swift',
           'Tivano/App/Views/Settings/ModelsSettingsPage.swift',
           'Tivano/Core/Models/Provider.swift',
           'Tivano/Resources/Assets.xcassets/'),
          'none (read-only)'),
    check('legacy_preference_writeback_checks', 'fast', (), 240, SWIFT,
          ('Tivano/App/AppSettings.swift', 'Tivano/Core/Support/TaskSleepPrevention.swift',
           'Tivano/UI/Theme/ThemeStyle.swift')),
    check('quick_run_checks', 'fast', (), 60, (),
          ('scripts/quick_run.sh',
           'Tivano/Core/Support/CaptureRun.swift',
           'Tivano/App/AppDelegate.swift',
           'Tivano/App/AppSettings.swift',
           'Tivano/App/Captures/ProductCaptures+Hydra.swift',
           'Tivano/App/Captures/TimelineStress.swift'),
          'none (read-only)'),
    check('settings_ux_overhaul_checks', 'fast', (), 180, SWIFT,
          ('Tivano/UI/Chrome/Chrome.swift',
           'Tivano/UI/Chrome/Haptics.swift',
           'Tivano/App/AppCommands.swift',
           'Tivano/App/Window/ThreadWindow.swift',
           'Tivano/App/GitHubConnection.swift',
           'Tivano/App/Views/Settings/SettingsView.swift',
           'Tivano/App/Views/Settings/ExtensionsSettingsPage.swift',
           'Tivano/App/Views/Settings/QuickChatSettingsSection.swift',
           'Tivano/App/Views/Settings/ConversationSettingsPage.swift',
           'Tivano/App/Views/Settings/ConnectionsSettingsPage.swift',
           'Tivano/App/Views/Settings/MCPSettingsPage.swift',
           'Tivano/App/Views/Settings/CodeHostsSection.swift',
           'Tivano/App/Views/Settings/ProviderSelectionSection.swift',
           'Tivano/App/Views/Settings/HydraSettingsPage.swift',
           'Tivano/App/Views/Settings/SubagentModesIntroCard.swift',
           'Tivano/App/Views/Settings/ChimeraPresetsSection.swift',
           'Tivano/App/Views/Settings/ChimeraRoleLibraryPopover.swift',
           'Tivano/App/Views/Settings/ComboSettingsSection.swift',
           'Tivano/App/Views/Chat/HydraIntroPopover.swift',
           'Tivano/App/Views/Composer/ModelTeamPanel.swift',
           'Tivano/App/AppSettings.swift',
           'Tivano/App/AppModel.swift',
           'Tivano/App/Runtime/ThreadRuntime.swift',
           'Tivano/App/Runtime/CodexVoicePreview.swift',
           'Tivano/Services/MCP/MCPProxy.swift',
           'docs/design/CONTRACT.md',
           'Tivano/Resources/Localizable.xcstrings',
           *paths(MODELS, 'Hydra.swift Hydra2.swift HydraPrompts+V2.swift HydraFileClaims.swift '
                  'HydraDelegationStream.swift Chimera.swift Voice.swift Shortcuts.swift '
                  'MCP.swift MCPCustom.swift RemoteMCP.swift'),
           *paths(SUPPORT, 'Coding.swift JSONValue.swift Formatting.swift PathIdentity.swift '
                  'CaptureRun.swift StdioProcess.swift StreamCoalescing.swift StdioFramer.swift '
                  'JSONRPC.swift Text.swift'),
           *paths(PROVIDERS, 'CodexSession.swift SessionSupport.swift ProviderRegistry.swift'))),
    check('new_thread_adaptive_checks', 'fast', (), 120, SWIFT,
          ('Tivano/App/AppSettings.swift',
           'Tivano/App/AppModel.swift',
           'Tivano/App/AppModel+Chimera.swift',
           'Tivano/App/AppModel+Hydra.swift',
           'Tivano/App/AppModel+HydraPairs.swift',
           'Tivano/App/AppModel+ProviderSwitch.swift',
           'Tivano/App/Control/EphemeralAgentRunner.swift',
           'Tivano/App/Views/Settings/SettingsView.swift',
           'Tivano/App/Views/Settings/ConversationSettingsPage.swift',
           'Tivano/App/QuickChat/QuickChatView.swift',
           'Tivano/App/Views/Composer/ModelTeamActions.swift',
           'Tivano/App/Views/Composer/ModelTeamPanel.swift')),
    check('lid_sleep_checks', 'fast', (), 120, SWIFT,
          ('Tivano/Core/Support/LidSleepSupport.swift',
           'Tivano/App/LidSleepController.swift',
           'Tivano/App/Views/Settings/LidSleepSettingsRow.swift',
           'Tivano/App/Views/Settings/ConversationSettingsPage.swift',
           'Tivano/App/Views/Settings/SettingsView.swift',
           'Tivano/App/Views/Chat/ChatView.swift',
           'Tivano/App/Views/RootView.swift',
           'Tivano/Resources/Localizable.xcstrings')),
    check('compact_replies_checks', 'fast', (), 240, SWIFT,
          ('Tivano/',  # The setting allowlist scans every Swift file.
           'Tivano/Core/Models/CompactReplyPolicy.swift',
           'Tivano/Core/Models/Provider.swift',
           'Tivano/App/Runtime/ThreadRuntime.swift',
           'Tivano/App/Runtime/ThreadRuntime+CompactReplies.swift',
           'Tivano/App/Runtime/ThreadRuntime+TivanoCode.swift',
           'Tivano/App/Views/Settings/SettingsView.swift',
           'Tivano/Services/Providers/TivanoCode/TivanoCodeSession.swift',
           'Tivano/Services/Providers/PiSession.swift')),
    check('runtime_storage_checks', 'slow', (), 7200, (*SWIFT, 'unprivileged'),
          (*paths(SUPPORT, 'HangWatchdog.swift JSONValue.swift ISO8601.swift RuntimeStorageUsage.swift '
                  'CaptureRun.swift StoragePaths.swift Text.swift'),
           'Tivano/App/AppUpdater.swift', 'Tivano/App/UpdateChecker.swift',
           'Tivano/Services/Store/Storage.swift',
           'Tivano/App/Views/Settings/StorageSettingsSections.swift'), 'build.noindex (temporary directory)'),
    check('data_safety_audit_checks', 'slow', ('{out}', '--git', '{git}'), 7200,
          (*SWIFT, 'git-cat-file-Z', 'unprivileged'),
          (*DOMAIN, 'Tivano/Services/Git/Git.swift', 'Tivano/Services/Git/TouchedPaths.swift',
           'Tivano/Core/Support/PathIdentity.swift', 'Tivano/Services/Store/Storage.swift', 'Tivano/Services/Store/Storage+Attachments.swift',
           'Tivano/Services/Store/DocumentPrefetch.swift', 'Tivano/Services/Store/LibraryPartitionStore.swift',
           'Tivano/Services/Store/StorageUsage.swift',
           'Tivano/Core/Models/Timeline.swift', 'Tivano/App/AppModel.swift',
           'Tivano/App/AppModel+Hydra.swift', 'Tivano/App/AppSettings.swift',
           *paths(SUPPORT, 'Coding.swift ISO8601.swift Shell.swift SharedLibraryLease.swift SharedResourceLock.swift CheckoutClaims.swift')),
          'fresh external directory'),
    check('local_control_checks', 'slow', ('{short}',), 1200, (*SWIFT, 'arm64', 'short-socket-path'),
          ('scripts/fixtures/local_control/', 'Tivano/Core/Models/LocalControl.swift',
           *paths('Tivano/Services/Control/', 'ControlSocket.swift ControlLedger.swift ControlCLIInstaller.swift'),
           'Tivano/Services/Store/ControlHistoryReader.swift', 'TivanoCLI/main.swift', 'TivanoCLI/ControlClient.swift',
           'Tivano/Resources/Localizable.xcstrings'), 'fresh /tmp/tvlc-*/lc directory'),
    check('dsh_adapter_stress', 'slow', (), 3000, (*SWIFT, '/usr/bin/sandbox-exec'),
          ('scripts/fixtures/dsh_adapter/', *ACP_SOURCES), 'build.noindex/dsh-adapter/run-*'),
    check('omp_adapter_stress', 'slow', ('--fake-only', '--output', '{out}'), 300, SWIFT,
          ('scripts/fixtures/omp_adapter/',
           *paths(PROVIDERS, 'PiRPCSession.swift OmpSession.swift PiCLISupport.swift OmpCLI.swift '
                  'CLIProbeCache.swift ProviderSession.swift SessionSupport.swift '
                  'UsageLimitSignal.swift ProviderRegistry.swift'),
           *paths(SUPPORT, 'StdioProcess.swift StreamCoalescing.swift StdioFramer.swift JSONValue.swift PendingReplies.swift RPCChannel.swift '
                  'StoragePaths.swift Text.swift Coding.swift'),
           *paths(MODELS, 'Provider.swift Requests.swift TokenSpend.swift AntiSlopPolicy.swift Timeline.swift '
                  'ProviderAccount.swift DshAgentMode.swift Voice.swift ZaiRegion.swift BYOKConfig.swift')),
          'external directory/run-*'),
    check('minimax_adapter_stress', 'slow', (), 900, (*SWIFT, '/usr/bin/sandbox-exec'),
          ('scripts/fixtures/dsh_adapter/', 'scripts/dsh_adapter_stress.py', *ACP_SOURCES), 'build.noindex/minimax-code/offline-*'),
    check('kimi_adapter_stress', 'slow', (), 900, (*SWIFT, '/usr/bin/sandbox-exec'),
          ('scripts/fixtures/dsh_adapter/', 'scripts/dsh_adapter_stress.py', 'scripts/kimi_adapter_stress.py', *ACP_SOURCES), 'build.noindex/kimi-code/offline-*'),
    check('grok_adapter_stress', 'slow', (), 900, (*SWIFT, '/usr/bin/sandbox-exec'),
          ('scripts/fixtures/dsh_adapter/', 'scripts/dsh_adapter_stress.py', 'scripts/grok_adapter_stress.py', *ACP_SOURCES), 'build.noindex/grok-build/offline-*'),
    check('consolidate_checkout_checks', 'slow', (), 900, ('git',),
          ('scripts/consolidate_checkout.py', 'scripts/consolidate_checkout_job.py')),
    check('reply_selection_checks', 'gui', (), 600, (*SWIFT, 'gui-session'),
          ('Tivano/App/Views/Chat/MessagePopoverMenu.swift', 'Tivano/UI/Chrome/Popovers.swift',
           'Tivano/App/Runtime/ThreadRuntime.swift', 'Tivano/App/Views/Chat/TimelineRows.swift')),
    check('selection_redraw_checks', 'gui', (), 600, (*SWIFT, 'gui-session'),
          ('Tivano/UI/Markdown/LinkParagraphView.swift',)),
    check('text_height_heal_checks', 'gui', (), 600, (*SWIFT, 'gui-session'),
          ('Tivano/UI/Markdown/LinkParagraphView.swift', 'Tivano/UI/Markdown/ProseRunView.swift',
           'Tivano/UI/Markdown/TextDisplayAudit.swift', 'Tivano/UI/Markdown/StreamVeil.swift',
           'Tivano/UI/Markdown/MarkdownView.swift', 'Tivano/App/Views/RootView.swift',
           'Tivano/App/Window/WindowManager.swift', 'Tivano/UI/Chrome/WindowChrome.swift',
           'Tivano/UI/Common/WorkingIndicators.swift', 'Tivano/App/Views/Chat/TimelineRows.swift')),
    check('host_nesting_harness_checks', 'gui', (), 300, (*SWIFT, 'gui-session'),
          ('Tivano/App/Views/RootView.swift', 'Tivano/App/Window/WindowManager.swift')),
    check('input_context_sync_checks', 'gui', (), 300, (*SWIFT, 'gui-session'),
          ('Tivano/UI/Markdown/LinkParagraphView.swift', 'Tivano/App/Views/Composer/ComposerTextView.swift')),
    check('ui_audit_checks', 'gui', (), 420, (*SWIFT, 'gui-session'),
          ('scripts/fixtures/ui_audit/', 'Tivano/App/Runtime/ThreadRuntime.swift',
           'Tivano/UI/Markdown/MarkdownView.swift', 'Tivano/UI/Markdown/MarkdownParser.swift',
           'Tivano/UI/Common/AttachmentPreview.swift', 'Tivano/UI/Common/AttachmentThumbnail.swift',
           'Tivano/App/Views/Composer/QuestionTab.swift', 'Tivano/App/Views/Composer/ComposerView.swift',
           'Tivano/UI/Chrome/Popovers.swift', 'Tivano/UI/Chrome/AnchoredPopover.swift', 'Tivano/UI/Chrome/Chrome.swift',
           'Tivano/UI/Theme/AppTheme.swift', 'Tivano/UI/Theme/ThemeStyle.swift', 'Tivano/UI/Theme/TypeScale.swift',
           *paths(SUPPORT, 'ThumbnailCache.swift RecentCache.swift MemoryPressure.swift Text.swift'),
           'Tivano/Core/Models/Requests.swift', 'Tivano/Services/Providers/ProviderSession.swift')),
    check('blackbox_replay_checks', 'gui', ('{short}',), 900,
          (*SWIFT, 'arm64', 'gui-session', 'short-socket-path', 'xcodebuild'),
          ('scripts/blackbox_replay/',
           'scripts/fixtures/blackbox_replay/',
           'Tivano/App/AppModel.swift', 'Tivano/App/AppModel+Hydra.swift',
           'Tivano/App/AppModel+Hydra2.swift', 'Tivano/App/AppDelegate.swift',
           'Tivano/App/TivanoApp.swift', 'Tivano/App/LibraryAccess.swift',
           'Tivano/App/Control/AppControlService.swift',
           'Tivano/App/Runtime/ThreadRuntime.swift',
           'Tivano/App/Runtime/ThreadRuntime+FollowUpBundle.swift',
           'Tivano/Core/Models/LocalControl.swift',
           'Tivano/Core/Support/CaptureRun.swift', 'Tivano/Core/Support/Shell.swift',
           'Tivano/Services/Control/ControlSocket.swift',
           'Tivano/Services/Providers/ACPCapabilities.swift',
           'Tivano/Services/Providers/ACPSession.swift',
           'Tivano/Services/Providers/ACPSession+Antigravity.swift',
           'Tivano/Services/Providers/ACPSession+CommandCode.swift',
           'Tivano/Services/Providers/ACPSession+Kimi.swift',
           'Tivano/Services/Providers/ACPSession+MiniMax.swift',
           'Tivano/Services/Providers/AntigravitySession.swift',
           'Tivano/Services/Providers/ClaudeSession.swift',
           'Tivano/Services/Providers/CodexSession.swift',
           'Tivano/Services/Providers/PiCLI.swift',
           'Tivano/Services/Providers/PiCLISupport.swift',
           'Tivano/Services/Providers/PiRPCSession.swift',
           'Tivano/Services/Providers/PiSession.swift',
           'Tivano/Services/Providers/ProviderRegistry.swift',
           'Tivano/Services/Store/Storage.swift',
           'Tivano/Services/Store/LibraryPartitionStore.swift',
           'Tivano/Services/Store/ControlHistoryReader.swift',
           'TivanoCLI/main.swift', 'TivanoCLI/ControlClient.swift'),
          'fresh /tmp/tvlc-*/lc directory'),
)


GLOBAL_TRIGGERS = ('project.yml', 'Tivano.xcodeproj/', 'scripts/verify.py')
APP_BUILD_TRIGGERS = (
    'Tivano/',
    'TivanoCLI/',
    'project.yml',
    'Tivano.xcodeproj/',
    'config/',
    'LICENSE',
    'THIRD_PARTY_NOTICES.md',
    'TRADEMARK.md',
)


def truthy(value):
    return str(value or '').strip().lower() in ('1', 'true', 'yes', 'on')


def clean_git_env():
    env = dict(os.environ, GIT_TERMINAL_PROMPT='0')
    for name in ('GIT_DIR', 'GIT_WORK_TREE', 'GIT_COMMON_DIR', 'GIT_INDEX_FILE'):
        env.pop(name, None)
    return env


def git_output(*args):
    return subprocess.check_output(['git', '-C', str(ROOT), *args], env=clean_git_env(),
                                   stderr=subprocess.PIPE, timeout=30)


def git_config_value(key, repo=None):
    target = ROOT if repo is None else repo
    try:
        result = subprocess.run(
            ['git', '-C', str(target), 'config', '--get', key],
            env=clean_git_env(),
            capture_output=True,
            text=True,
            timeout=10,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    return result.stdout.strip() if result.returncode == 0 else None


def is_ci_owned(repo=None):
    return truthy(git_config_value('tivano.ci.owned', repo=repo))


def resolve_default_base(head=None, repo=None):
    target = ROOT if repo is None else Path(repo)
    env = clean_git_env()

    def run_git(*args):
        return subprocess.run(
            ['git', '-C', str(target), *args],
            env=env,
            capture_output=True,
            text=True,
            timeout=10,
        )

    try:
        if head:
            head_sha = head
        else:
            res = run_git('rev-parse', '--verify', 'HEAD^{commit}')
            if res.returncode != 0:
                return 'main'
            head_sha = res.stdout.strip()
        main_res = run_git('rev-parse', '--verify', '--quiet', 'refs/heads/main^{commit}')
        main_sha = main_res.stdout.strip() if main_res.returncode == 0 else None
        branch_matches = []
        for branch in ('preview', 'beta'):
            branch_res = run_git('rev-parse', '--verify', '--quiet', f'refs/heads/{branch}^{{commit}}')
            if branch_res.returncode != 0:
                continue
            branch_sha = branch_res.stdout.strip()
            mb = run_git('merge-base', branch_sha, head_sha)
            mb_sha = mb.stdout.strip() if mb.returncode == 0 else None
            if main_sha:
                if mb_sha is not None:
                    anc = run_git('merge-base', '--is-ancestor', mb_sha, main_sha)
                    if anc.returncode == 1:
                        branch_matches.append((branch, branch_sha, mb_sha))
            else:
                branch_matches.append((branch, branch_sha, mb_sha))
        if len(branch_matches) == 1:
            return branch_matches[0][0]
        if len(branch_matches) > 1:
            sym = run_git('symbolic-ref', '--quiet', '--short', 'HEAD')
            head_cur = run_git('rev-parse', '--verify', '--quiet', 'HEAD^{commit}')
            if (sym.returncode == 0 and head_cur.returncode == 0
                    and head_cur.stdout.strip() == head_sha):
                cur_branch = sym.stdout.strip()
                if any(b == cur_branch for b, _, _ in branch_matches):
                    return cur_branch
            (b1, sha1, mb1), (b2, sha2, mb2) = branch_matches[0], branch_matches[1]
            if mb1 and mb2 and mb1 != mb2:
                if run_git('merge-base', '--is-ancestor', mb1, mb2).returncode == 0:
                    return b2
                if run_git('merge-base', '--is-ancestor', mb2, mb1).returncode == 0:
                    return b1
            if mb1 == sha1 and mb2 != sha2:
                return b1
            if mb2 == sha2 and mb1 != sha1:
                return b2
            return b1
        if main_sha and head_sha == main_sha:
            status_res = run_git('status', '--porcelain', '-z', '--untracked-files=all')
            if status_res.returncode == 0 and not status_res.stdout:
                parent_res = run_git('rev-parse', '--verify', '--quiet', 'refs/heads/main~1^{commit}')
                if parent_res.returncode == 0:
                    return 'main~1'
    except (OSError, subprocess.SubprocessError):
        return 'main'
    return 'main'


def resolve_throttle_policy(args, repo=None, environ=None, cpu_count=None, platform_name=None):
    env = os.environ if environ is None else environ
    ncpu = (os.cpu_count() or 4) if cpu_count is None else cpu_count
    plat = sys.platform if platform_name is None else platform_name
    full_speed = bool(
        getattr(args, 'full_speed', False)
        or truthy(env.get('TIVANO_VERIFY_FULL_SPEED'))
        or truthy(git_config_value('tivano.verify.fullSpeed', repo=repo))
        or is_ci_owned(repo=repo)
    )
    raw_jobs = getattr(args, 'jobs', None)
    if raw_jobs is None:
        env_jobs = env.get('TIVANO_VERIFY_JOBS')
        if env_jobs is not None and str(env_jobs).strip():
            raw_jobs = str(env_jobs).strip()
        else:
            cfg_jobs = git_config_value('tivano.verify.jobs', repo=repo)
            if cfg_jobs is not None and cfg_jobs.strip():
                raw_jobs = cfg_jobs.strip()
    if raw_jobs is not None:
        try:
            jobs = int(raw_jobs)
        except (ValueError, TypeError) as error:
            raise ValueError('jobs must be >= 0') from error
        if jobs < 0:
            raise ValueError('jobs must be >= 0')
    elif full_speed:
        jobs = 0
    else:
        jobs = max(2, ncpu - 2) if ncpu >= 4 else 0
    low_priority = (not full_speed) and (plat == 'darwin')
    return {'full_speed': full_speed, 'low_priority': low_priority, 'jobs': jobs}


def resolve_check_workers(args, policy=None, repo=None, environ=None, cpu_count=None) -> int:
    env = os.environ if environ is None else environ
    ncpu = (os.cpu_count() or 4) if cpu_count is None else cpu_count
    raw_workers = getattr(args, 'check_workers', None)
    if raw_workers is None:
        env_workers = env.get('TIVANO_VERIFY_CHECK_WORKERS')
        if env_workers is not None and str(env_workers).strip():
            raw_workers = str(env_workers).strip()
        else:
            cfg_workers = git_config_value('tivano.verify.checkWorkers', repo=repo)
            if cfg_workers is not None and cfg_workers.strip():
                raw_workers = cfg_workers.strip()
    if raw_workers is not None:
        if isinstance(raw_workers, bool):
            raise ValueError('check_workers must be >= 1')
        try:
            workers = int(raw_workers)
        except (ValueError, TypeError) as error:
            raise ValueError('check_workers must be >= 1') from error
        if workers < 1:
            raise ValueError('check_workers must be >= 1')
        return workers
    if policy is not None:
        full_speed = bool(policy.get('full_speed', False))
    else:
        full_speed = bool(
            getattr(args, 'full_speed', False)
            or truthy(env.get('TIVANO_VERIFY_FULL_SPEED'))
            or truthy(git_config_value('tivano.verify.fullSpeed', repo=repo))
            or is_ci_owned(repo=repo)
        )
    return min(4, max(2, ncpu // 2)) if full_speed else min(2, max(1, ncpu // 2))


def slot_module_cache_dir(artifact_root_path, slot_id):
    path = Path(artifact_root_path) / 'private-artifacts/verify-module-cache.noindex' / f'slot-{slot_id}'
    path.mkdir(parents=True, mode=0o700, exist_ok=True)
    return path


def acquire_slot_module_cache(artifact_root_path, run_path, preferred_slot=0, max_slots=16):
    """Claim an exclusively locked persistent module-cache slot across concurrent worktrees.

    Lock files live as siblings (`slot-<id>.lock`) so wiping a corrupted `slot-<id>/` directory
    never unlinks the locked inode. Falls back to a per-run directory if all shared slots are busy.
    """
    cache_root = Path(artifact_root_path) / 'private-artifacts/verify-module-cache.noindex'
    try:
        cache_root.mkdir(parents=True, mode=0o700, exist_ok=True)
        order = [preferred_slot] + [i for i in range(max_slots) if i != preferred_slot]
        for slot_id in order:
            lock_path = cache_root / f'slot-{slot_id}.lock'
            fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError:
                os.close(fd)
                continue
            slot_dir = cache_root / f'slot-{slot_id}'
            slot_dir.mkdir(parents=True, mode=0o700, exist_ok=True)
            return slot_dir, fd, False
    except OSError:
        pass
    fallback = Path(run_path) / '.module-cache' / f'fallback-{uuid.uuid4().hex[:8]}'
    fallback.mkdir(parents=True, mode=0o700, exist_ok=True)
    return fallback, None, True


def write_summary_atomic(path, report):
    target = Path(path)
    target.parent.mkdir(parents=True, exist_ok=True)
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(
            mode='w', encoding='utf-8', dir=str(target.parent),
            prefix='.' + target.name + '.', suffix='.tmp', delete=False,
        ) as handle:
            temporary = Path(handle.name)
            handle.write(json.dumps(report, indent=2, ensure_ascii=True) + '\n')
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(str(temporary), str(target))
        temporary = None
    finally:
        if temporary is not None:
            try:
                temporary.unlink()
            except OSError:
                pass


def low_priority_prefix(enabled, platform_name=None):
    plat = sys.platform if platform_name is None else platform_name
    if not enabled or plat != 'darwin':
        return []
    prefix = []
    if Path('/usr/sbin/taskpolicy').is_file():
        prefix.extend(['/usr/sbin/taskpolicy', '-c', 'utility'])
    if Path('/usr/bin/nice').is_file():
        prefix.extend(['/usr/bin/nice', '-n', '10'])
    return prefix


def acquire_derived_data(artifact_root_path, isolated=False, repo=None, environ=None):
    target = ROOT if repo is None else Path(repo)
    env = os.environ if environ is None else environ
    local_dir = str(Path(target) / 'build.noindex/verify-derived')
    if isolated or truthy(env.get('TIVANO_VERIFY_ISOLATED_DERIVED')) or is_ci_owned(repo=target):
        return (local_dir, None, 'worktree-local')
    shared_dir = Path(artifact_root_path) / 'private-artifacts/verify-derived.noindex'
    try:
        shared_dir.mkdir(parents=True, mode=0o700, exist_ok=True)
        fd = os.open(shared_dir / '.verify-build.lock', os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            os.close(fd)
            return (local_dir, None, 'worktree-local (shared busy)')
        return (str(shared_dir), fd, 'shared')
    except OSError:
        return (local_dir, None, 'worktree-local (shared unavailable)')


def matches(path, trigger):
    return path == trigger.rstrip('/') or path.startswith(trigger.rstrip('/') + '/')


def selection(args, changed):
    broad = [p for p in changed if any(matches(p, t) for t in GLOBAL_TRIGGERS)]
    selected = {}
    for item in CHECKS:
        hits = [p for p in changed if any(matches(p, t) for t in item.triggers)]
        if args.only is not None:
            enabled = item.name in args.only
            reason = '--only' if enabled else 'excluded by --only'
        elif item.layer == 'gui':
            enabled, reason = args.gui, '--gui' if args.gui else 'requires --gui'
        elif args.all:
            enabled, reason = True, '--all'
        elif item.layer == 'slow' and not args.slow:
            if broad or hits:
                enabled, reason = False, 'slow: runs on build host (use --slow)'
            else:
                enabled, reason = False, 'no matching changed input'
        elif broad:
            enabled, reason = True, 'global trigger: ' + ', '.join(broad)
        else:
            enabled, reason = bool(hits), 'trigger: ' + ', '.join(hits) if hits else 'no matching changed input'
        selected[item.name] = {'selected': enabled, 'reason': reason}
    return selected


def build_selection(args, changed, selected=None):
    if args.skip_build:
        return False, '--skip-build'
    if args.build:
        return True, '--build'
    if args.all or args.only is not None:
        return True, 'default build'
    hits = [p for p in changed if any(matches(p, t) for t in APP_BUILD_TRIGGERS)]
    if hits:
        return True, 'trigger: ' + ', '.join(hits)
    if selected and any(selected[c.name]['selected'] and 'xcodebuild' in c.prerequisites for c in CHECKS):
        return True, 'selected check requires built app'
    return False, 'no matching app-build input (use --build)'


def artifact_root():
    common = Path(os.fsdecode(git_output('rev-parse', '--git-common-dir')).strip())
    common = (ROOT / common).resolve()
    source = common.parent
    override = os.environ.get('TIVANO_ARTIFACTS_ROOT')
    root = Path(override) if override is not None else source.parent
    if not root.is_absolute():
        raise ValueError('TIVANO_ARTIFACTS_ROOT must be absolute')
    root = root.resolve()
    sources = {ROOT, source}
    for field in git_output('worktree', 'list', '--porcelain', '-z').split(b'\0'):
        if field.startswith(b'worktree '):
            sources.add(Path(os.fsdecode(field[9:])).resolve())
    if any(root == tree or tree in root.parents for tree in sources):
        raise ValueError('artifact root must be outside every source checkout')
    return root


def missing_prerequisites(requirements, run, git, short=None):
    missing = []
    for requirement in requirements:
        try:
            if requirement == 'macOS':
                ok = sys.platform == 'darwin'
            elif requirement == 'arm64':
                ok = platform.machine() == 'arm64'
            elif requirement == 'unprivileged':
                ok = hasattr(os, 'geteuid') and os.geteuid() != 0
            elif requirement == 'short-socket-path':
                ok = short is not None and len(os.fsencode(short / 'data/q/control.sock')) < 104
            elif requirement == 'gui-session':
                ok = subprocess.run(['/bin/launchctl', 'print', f'gui/{os.getuid()}'],
                                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=10).returncode == 0
            elif requirement == 'xcrun':
                ok = all(subprocess.run(['xcrun', *arguments], stdout=subprocess.DEVNULL,
                         stderr=subprocess.DEVNULL, timeout=30).returncode == 0
                         for arguments in (('--find', 'swiftc'), ('--sdk', 'macosx', '--show-sdk-path')))
            elif requirement == 'bun':
                candidates = (shutil.which('bun'), str(Path.home() / '.bun/bin/bun'), '/opt/homebrew/bin/bun')
                ok = any(candidate and os.path.isfile(candidate) and os.access(candidate, os.X_OK)
                         for candidate in candidates)
            elif requirement == 'git-cat-file-Z':
                result = subprocess.run([git, 'cat-file', '-h'], cwd=ROOT,
                                        capture_output=True, timeout=10)
                ok = b'-Z' in result.stdout + result.stderr
            else:
                ok = shutil.which(requirement) is not None
        except (OSError, subprocess.TimeoutExpired):
            ok = False
        if not ok:
            missing.append(requirement)
    return missing


def stop_process(process):
    # Some stress harnesses start their own sessions; include those descendants.
    descendants = {process.pid}
    try:
        rows = subprocess.check_output(['ps', '-axo', 'pid=,ppid='], timeout=5, text=True)
        pairs = [tuple(map(int, line.split())) for line in rows.splitlines()]
        while True:
            children = {pid for pid, parent in pairs if parent in descendants}
            if children <= descendants:
                break
            descendants |= children
    except (OSError, ValueError, subprocess.SubprocessError):
        pass
    for pid in descendants:
        try:
            os.killpg(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    for pid in descendants:
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    process.wait()


def clone_built_app(source_app, destination_app):
    destination_app.parent.mkdir(parents=True, mode=0o700, exist_ok=True)
    cp = subprocess.run(
        ['/bin/cp', '-cR', str(source_app), str(destination_app)],
        capture_output=True, text=True, timeout=120,
    )
    if cp.returncode == 0:
        return
    shutil.rmtree(destination_app, ignore_errors=True)
    subprocess.run(
        ['/usr/bin/ditto', str(source_app), str(destination_app)],
        check=True, capture_output=True, text=True, timeout=300,
    )


def execute(name, command, timeout, prerequisites, run, git, short=None, low_priority=False, built_app=None,
            extra_env=None, active_processes=None, active_lock=None, stop_event=None):
    started = time.monotonic()
    log_path = Path(run) / (name + '.log')
    row = {'command': command, 'timeout': timeout, 'log': str(log_path)}
    missing = missing_prerequisites(prerequisites, run, git, short)
    with log_path.open('w') as log:
        if short is not None:
            row['artifacts'] = str(short)
            log.write('Check artifacts: ' + str(short) + '\n')
            log.flush()
        if missing:
            row.update(status='MISSING-PREREQ', missing_prerequisites=missing)
            log.write('Missing prerequisites: ' + ', '.join(missing) + '\n')
            if 'short-socket-path' in missing:
                log.write('The isolated /tmp socket path must be shorter than 104 bytes.\n')
        elif stop_event is not None and stop_event.is_set():
            row.update(status='NOT-RUN', reason='fail-fast')
        else:
            try:
                env = dict(os.environ, PYTHONDONTWRITEBYTECODE='1')
                if built_app is not None:
                    env['TIVANO_DEV_APP'] = str(built_app)
                if extra_env:
                    env.update({str(k): str(v) for k, v in extra_env.items()})
                process = subprocess.Popen([*low_priority_prefix(low_priority), *command],
                                           cwd=ROOT, env=env, stdout=log,
                                           stderr=subprocess.STDOUT, start_new_session=True)
                aborted_after_spawn = False
                if active_processes is not None:
                    if active_lock is not None:
                        with active_lock:
                            if isinstance(active_processes, list):
                                active_processes.append(process)
                            else:
                                active_processes.add(process)
                            aborted_after_spawn = stop_event is not None and stop_event.is_set()
                    else:
                        if isinstance(active_processes, list):
                            active_processes.append(process)
                        else:
                            active_processes.add(process)
                        aborted_after_spawn = stop_event is not None and stop_event.is_set()
                try:
                    if aborted_after_spawn:
                        stop_process(process)
                        row.update(status='NOT-RUN', reason='fail-fast')
                    else:
                        code = process.wait(timeout=timeout)
                        row.update(status='PASS' if code == 0 else 'FAIL', exit_code=code)
                except subprocess.TimeoutExpired:
                    stop_process(process)
                    row.update(status='TIMEOUT')
                except KeyboardInterrupt:
                    stop_process(process)
                    row.update(status='FAIL', error='interrupted', interrupted=True)
                finally:
                    if active_processes is not None:
                        if active_lock is not None:
                            with active_lock:
                                if isinstance(active_processes, list):
                                    try:
                                        active_processes.remove(process)
                                    except ValueError:
                                        pass
                                else:
                                    active_processes.discard(process)
                        else:
                            if isinstance(active_processes, list):
                                try:
                                    active_processes.remove(process)
                                except ValueError:
                                    pass
                            else:
                                active_processes.discard(process)
            except OSError as error:
                row.update(status='FAIL', error=str(error))
                log.write(str(error) + '\n')
    row['seconds'] = round(time.monotonic() - started, 3)
    return row


def run_checks(checks, selected, report, run, git, artifact_root_path, policy, check_workers,
               fail_fast=False, built_app=None, build_failed=False, save_callback=None, runner=None,
               isolated_derived_data=False):
    run_path = Path(run)
    runner_fn = execute if runner is None else runner
    existing_checks = report.get('checks') or {}
    ordered_checks = {}
    for item in checks:
        entry = selected[item.name]
        if item.name in existing_checks:
            ordered_checks[item.name] = existing_checks[item.name]
        else:
            ordered_checks[item.name] = dict(
                entry,
                layer=item.layer,
                seconds=0,
                log=None,
                status='pending' if entry['selected'] else 'not selected',
            )
    report['checks'] = ordered_checks

    def do_save():
        if save_callback is not None:
            save_callback()

    if build_failed:
        for item in checks:
            if selected[item.name]['selected']:
                report['checks'][item.name].update(status='NOT-RUN', reason='build failed')
        do_save()
        return False, False

    parallel_fast = [
        item for item in checks
        if selected[item.name]['selected'] and item.layer == 'fast' and not item.serial
    ]
    serial_checks = [
        item for item in checks
        if selected[item.name]['selected'] and not (item.layer == 'fast' and not item.serial)
    ]

    worker_count = max(1, int(check_workers))
    report_lock = threading.Lock()
    active_lock = threading.Lock()
    active_processes = set()
    stop_event = threading.Event()
    state = {'interrupted': False, 'failed_fast': False}

    def stop_active_processes():
        with active_lock:
            procs = list(active_processes)
        for proc in procs:
            try:
                stop_process(proc)
            except OSError:
                pass

    def mark_remaining_not_run(items):
        changed_any = False
        with report_lock:
            reason = 'interrupted' if state['interrupted'] else 'fail-fast'
            for item in items:
                if report['checks'][item.name]['status'] == 'pending':
                    report['checks'][item.name].update(status='NOT-RUN', reason=reason)
                    changed_any = True
            if changed_any:
                do_save()

    def run_one(item, slot_id):
        slot_dir, slot_lock_fd, is_fallback = acquire_slot_module_cache(
            artifact_root_path, run_path, preferred_slot=slot_id,
        )
        extra_env = {
            'TIVANO_SWIFT_MODULE_CACHE': str(slot_dir),
            'CLANG_MODULE_CACHE_PATH': str(slot_dir),
            'SWIFT_MODULECACHE_PATH': str(slot_dir),
        }
        with report_lock:
            print('Running ' + item.name, flush=True)
        short = None
        result = None
        try:
            if 'short-socket-path' in item.prerequisites:
                # Retain this separate artifact tree, including on failure.
                short = Path(tempfile.mkdtemp(prefix='tvlc-', dir='/tmp')).resolve() / 'lc'
            command = item.command(run_path, git, short)
            if item.name == 'tivano_logic_tests':
                if 'jobs' in policy and policy['jobs'] is not None:
                    command.extend(['--jobs', str(int(policy['jobs']))])
                if isolated_derived_data:
                    command.append('--isolated-derived-data')
                    extra_env['TIVANO_VERIFY_ISOLATED_DERIVED'] = '1'
            runner_kwargs = {
                'low_priority': (bool(policy.get('low_priority', False)) and item.layer != 'gui'),
                'built_app': built_app,
                'extra_env': extra_env,
                'active_processes': active_processes,
                'active_lock': active_lock,
            }
            if runner is None:
                runner_kwargs['stop_event'] = stop_event
            result = runner_fn(
                item.name,
                command,
                item.timeout,
                item.prerequisites,
                run_path,
                git,
                short,
                **runner_kwargs,
            )
        except KeyboardInterrupt:
            stop_active_processes()
            result = {'status': 'FAIL', 'error': 'interrupted', 'interrupted': True}
        except OSError as error:
            log_path = run_path / (item.name + '.log')
            log_path.write_text(str(error) + '\n')
            result = {'status': 'FAIL', 'error': str(error), 'log': str(log_path)}
            if short is not None:
                result['artifacts'] = str(short)
                with log_path.open('a') as log:
                    log.write('Check artifacts: ' + str(short) + '\n')
        finally:
            killed_by_signal = isinstance(result, dict) and isinstance(result.get('exit_code'), int) and result['exit_code'] < 0
            should_wipe = (
                is_fallback
                or result is None
                or result.get('status') == 'TIMEOUT'
                or bool(result.get('interrupted'))
                or killed_by_signal
                or stop_event.is_set()
            )
            try:
                if should_wipe:
                    shutil.rmtree(slot_dir, ignore_errors=True)
            finally:
                if slot_lock_fd is not None:
                    os.close(slot_lock_fd)
        should_stop_active = False
        with report_lock:
            report['checks'][item.name].update(result)
            if result.get('interrupted'):
                state['interrupted'] = True
                stop_event.set()
                should_stop_active = True
            elif fail_fast and not state['interrupted'] and result.get('status') in ('FAIL', 'TIMEOUT'):
                state['failed_fast'] = True
                stop_event.set()
                should_stop_active = True
            do_save()
        if should_stop_active:
            stop_active_processes()

    if worker_count > 1 and len(parallel_fast) > 1:
        slots = queue.Queue()
        for slot_id in range(worker_count):
            slots.put(slot_id)

        def run_parallel_item(item):
            if stop_event.is_set():
                with report_lock:
                    if report['checks'][item.name]['status'] == 'pending':
                        reason = 'interrupted' if state['interrupted'] else 'fail-fast'
                        report['checks'][item.name].update(status='NOT-RUN', reason=reason)
                        do_save()
                return
            slot_id = slots.get()
            try:
                if stop_event.is_set():
                    with report_lock:
                        if report['checks'][item.name]['status'] == 'pending':
                            reason = 'interrupted' if state['interrupted'] else 'fail-fast'
                            report['checks'][item.name].update(status='NOT-RUN', reason=reason)
                            do_save()
                    return
                run_one(item, slot_id)
            finally:
                slots.put(slot_id)

        executor = ThreadPoolExecutor(max_workers=worker_count)
        future_to_item = {}
        try:
            for item in parallel_fast:
                future = executor.submit(run_parallel_item, item)
                future_to_item[future] = item
            pending = set(future_to_item.keys())
            while pending:
                done, pending = wait(pending, timeout=0.2, return_when=FIRST_COMPLETED)
                for future in done:
                    try:
                        future.result()
                    except Exception as error:
                        item = future_to_item[future]
                        with report_lock:
                            report['checks'][item.name].update(status='FAIL', error=str(error))
                            if fail_fast and not state['interrupted']:
                                state['failed_fast'] = True
                                stop_event.set()
                            do_save()
                if stop_event.is_set():
                    for future in list(pending):
                        if future.cancel():
                            pending.discard(future)
                            item = future_to_item[future]
                            with report_lock:
                                if report['checks'][item.name]['status'] == 'pending':
                                    reason = 'interrupted' if state['interrupted'] else 'fail-fast'
                                    report['checks'][item.name].update(status='NOT-RUN', reason=reason)
                                    do_save()
                    stop_active_processes()
        except KeyboardInterrupt:
            with report_lock:
                state['interrupted'] = True
                stop_event.set()
            for future in list(future_to_item.keys()):
                future.cancel()
            stop_active_processes()
        finally:
            executor.shutdown(wait=True)
        if state['interrupted'] or state['failed_fast']:
            mark_remaining_not_run(parallel_fast)
    else:
        try:
            for item in parallel_fast:
                if state['interrupted'] or state['failed_fast']:
                    mark_remaining_not_run(parallel_fast)
                    break
                run_one(item, 0)
        except KeyboardInterrupt:
            with report_lock:
                state['interrupted'] = True
                stop_event.set()
            stop_active_processes()
            mark_remaining_not_run(parallel_fast)

    try:
        for item in serial_checks:
            if state['interrupted'] or state['failed_fast']:
                mark_remaining_not_run(serial_checks)
                break
            run_one(item, 0)
    except KeyboardInterrupt:
        with report_lock:
            state['interrupted'] = True
            stop_event.set()
        stop_active_processes()
        mark_remaining_not_run(serial_checks)

    if state['interrupted'] or state['failed_fast']:
        mark_remaining_not_run([*parallel_fast, *serial_checks])
    return state['interrupted'], state['failed_fast']


def print_build_errors(log_path):
    following_failures = False
    printed = 0
    with Path(log_path).open(errors='replace') as log:
        for line in log:
            if 'The following build commands failed' in line:
                following_failures = True
            if 'error:' in line or (following_failures and line.strip()):
                print(line.rstrip())
                printed += 1
                if printed == 10:
                    break


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    if sys.flags.optimize:
        parser.error('run without -O or PYTHONOPTIMIZE; assertions must remain enabled')
    parser.add_argument('--base', default=None, help='git base commit/ref for changed-file detection (default: auto-detect main, preview, or beta)')
    group = parser.add_mutually_exclusive_group()
    group.add_argument('--all', action='store_true', help='run build and all fast and slow checks (plus GUI checks with --gui)')
    group.add_argument('--only', help='comma-separated check names to run; GUI checks also require --gui')
    parser.add_argument('--slow', action='store_true', help='include slow checks matched by changed paths in default selection')
    parser.add_argument('--gui', action='store_true', help='include checks requiring a logged-in graphical session')
    parser.add_argument('--fail-fast', action='store_true', help='stop after the first FAIL or TIMEOUT check and mark remaining selected checks NOT-RUN')
    parser.add_argument('--list', action='store_true', help='print selection, arguments, coverage and reasons; execute nothing')
    parser.add_argument('--full-speed', action='store_true', help='disable low-priority background scheduling and default parallel job limit')
    parser.add_argument('--jobs', type=int, default=None, help='xcodebuild parallel jobs override (0 lets Xcode decide)')
    parser.add_argument('--check-workers', type=int, default=None, help='parallel worker count for independent fast checks (1 runs serially)')
    parser.add_argument('--isolated-derived-data', '--isolated-derived', dest='isolated_derived_data', action='store_true', help='use worktree-local DerivedData instead of the shared verify cache')
    build_group = parser.add_mutually_exclusive_group()
    build_group.add_argument('--build', action='store_true', help='force the app build even when no app-build inputs changed')
    build_group.add_argument('--skip-build', action='store_true', help='skip the app build')
    args = parser.parse_args()
    def handle_sigterm(_signum, _frame):
        raise KeyboardInterrupt('SIGTERM')

    previous_sigterm = signal.signal(signal.SIGTERM, handle_sigterm)
    try:
        return _main_body(args, parser)
    finally:
        signal.signal(signal.SIGTERM, previous_sigterm)


def _main_body(args, parser):
    if args.only is not None:
        args.only = args.only.split(',')
        unknown = set(args.only) - {c.name for c in CHECKS}
        if unknown:
            parser.error('unknown check names: ' + ', '.join(sorted(unknown)))
        if not args.gui and any(c.layer == 'gui' and c.name in args.only for c in CHECKS):
            parser.error('GUI checks require --gui even with --only')
    try:
        policy = resolve_throttle_policy(args)
        check_workers = resolve_check_workers(args, policy=policy)
        head = git_output('rev-parse', 'HEAD').decode().strip()
        if args.base is None:
            args.base = resolve_default_base(head=head)
        try:
            base_ref = git_output('rev-parse', '--verify', '--end-of-options',
                                  args.base + '^{commit}').decode().strip()
            base = git_output('merge-base', base_ref, 'HEAD').decode().strip()
        except subprocess.CalledProcessError:
            parser.error('--base must name a commit with a common ancestor of HEAD')
        committed = git_output('diff', '--name-only', '--no-renames', '-z', base, 'HEAD', '--')
        staged = git_output('diff', '--cached', '--name-only', '--no-renames', '-z', 'HEAD', '--')
        working = git_output('diff', '--name-only', '--no-renames', '-z', '--')
        untracked = git_output('ls-files', '--others', '--exclude-standard', '-z')
        changed = sorted({os.fsdecode(p) for p in (committed + staged + working + untracked).split(b'\0') if p})
        dirty = bool(git_output('status', '--porcelain', '-z', '--untracked-files=all'))
        root = artifact_root()
    except ValueError as error:
        parser.error(str(error))
    except (OSError, subprocess.SubprocessError) as error:
        print(f'FAIL: cannot inspect repository: {error}', file=sys.stderr)
        return 1
    selected = selection(args, changed)
    build_selected, build_reason = build_selection(args, changed, selected)
    if args.list:
        for item in CHECKS:
            entry = selected[item.name]
            print(f"{item.name} [{item.layer}]: {'selected' if entry['selected'] else 'not selected'} — {entry['reason']}")
            print(f'  args={item.arguments!r}; timeout={item.timeout}s; prerequisites={item.prerequisites!r}; output={item.output}')
            print('  triggers: ' + ', '.join(item.triggers))
        print(f"build: {'selected' if build_selected else 'not selected'} — {build_reason}")
        print('  triggers: ' + ', '.join(APP_BUILD_TRIGGERS))
        print(f'base: {args.base} (merge-base {base})')
        print(f"scheduling: full_speed={policy['full_speed']} low_priority={policy['low_priority']} jobs={policy['jobs']} check_workers={check_workers}")
        return 0
    stamp = datetime.now(timezone.utc).strftime('%y%m%dT%H%M%SZ')
    suffix = hashlib.sha256(uuid.uuid4().bytes).hexdigest()[:6]
    run = root / 'private-artifacts/verify' / (stamp + '-' + suffix)
    run.mkdir(parents=True, mode=0o700, exist_ok=False)
    git = shutil.which('git') or 'git'
    report = {'head': head, 'dirty': dirty, 'base': args.base, 'merge_base': base,
              'changed_files': changed, 'artifacts': str(run),
              'throttle': dict(policy, check_workers=check_workers),
              'checks': {},
              'build': {'status': 'pending' if build_selected else 'not selected',
                        'reason': build_reason}}
    for item in CHECKS:
        entry = selected[item.name]
        report['checks'][item.name] = dict(entry, layer=item.layer, seconds=0, log=None,
                                         status='pending' if entry['selected'] else 'not selected')

    def save():
        write_summary_atomic(run / 'summary.json', report)

    save()
    # Fail before the build, not after it and every earlier check, when a selected
    # check cannot run here (e.g. no logged-in GUI session on the build host).
    preflight = {}
    for item in CHECKS:
        if selected[item.name]['selected']:
            needs = tuple(r for r in item.prerequisites if r != 'short-socket-path')
            missing = missing_prerequisites(needs, run, git)
            if missing:
                preflight[item.name] = missing
    if preflight:
        for name, missing in preflight.items():
            report['checks'][name].update(status='MISSING-PREREQ', missing_prerequisites=missing)
            print(f'{name}: missing prerequisites: ' + ', '.join(missing), file=sys.stderr)
        for row in report['checks'].values():
            if row['status'] == 'pending':
                row.update(status='NOT-RUN', reason='missing prerequisites')
        if build_selected:
            report['build'].update(status='NOT-RUN', reason='missing prerequisites')
        save()
        print('Artifacts: ' + str(run))
        return 1
    built_app_path = None
    needs_built_app = any(
        selected[c.name]['selected'] and 'xcodebuild' in c.prerequisites for c in CHECKS
    )
    if build_selected:
        derived_path, derived_lock_fd, derived_mode = acquire_derived_data(
            root, isolated=args.isolated_derived_data)
        try:
            print(f'Running build (derivedData: {derived_mode})', flush=True)
            build_cmd = ['xcodebuild', '-project', 'Tivano.xcodeproj',
                         '-scheme', 'Tivano', '-configuration', 'Debug',
                         '-derivedDataPath', derived_path]
            if policy['jobs'] > 0:
                build_cmd.extend(['-jobs', str(policy['jobs'])])
            build_cmd.extend(['-skipPackagePluginValidation', '-skipMacroValidation', 'build'])
            report['build'] = execute('build', build_cmd, 3600, ('macOS', 'xcodebuild'),
                                      run, git, low_priority=policy['low_priority'])
            report['build']['derived_data_mode'] = derived_mode
            report['build']['derived_data_path'] = derived_path
            if report['build']['status'] == 'PASS' and needs_built_app:
                source_app = Path(derived_path) / 'Build/Products/Debug/Tivano Dev.app'
                snapshot_app = run / 'app/Tivano Dev.app'
                try:
                    clone_built_app(source_app, snapshot_app)
                    built_app_path = snapshot_app
                    report['build']['app_snapshot'] = str(snapshot_app)
                except (OSError, subprocess.SubprocessError) as error:
                    report['build'].update(status='FAIL', error=f'failed to snapshot built app: {error}')
        finally:
            if derived_lock_fd is not None:
                os.close(derived_lock_fd)
        save()
    build_failed = build_selected and report['build']['status'] != 'PASS'
    if build_failed:
        print_build_errors(report['build']['log'])
    interrupted, failed_fast = run_checks(
        CHECKS, selected, report, run, git, root, policy, check_workers,
        fail_fast=args.fail_fast, built_app=built_app_path,
        build_failed=build_failed, save_callback=save,
        isolated_derived_data=args.isolated_derived_data,
    )
    if interrupted or failed_fast:
        save()
    print(f"{'Check':34} {'Status':16} Seconds")
    for name, row in [('build', report['build']), *report['checks'].items()]:
        print(f"{name:34} {row['status']:16} {row.get('seconds', 0):7.1f}  {row.get('reason', '')}")
    print('Artifacts: ' + str(run))
    if interrupted or report['build'].get('interrupted'):
        return 130
    return int(any(row['status'] not in ('PASS', 'not selected')
                   for row in [report['build'], *report['checks'].values()]))


if __name__ == '__main__':
    sys.exit(main())
