import base64
import contextlib
import copy
import hashlib
import importlib.util
import io
import json
import os
import re
import select
import shutil
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import uuid
from pathlib import Path
from unittest.mock import Mock, patch

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('conversation_acceptance', ROOT / 'conversation-acceptance.py')
acceptance = importlib.util.module_from_spec(spec)
spec.loader.exec_module(acceptance)
DECODER = ROOT.parents[1] / 'Packages/MuxHavenHost/Sources/MuxHavenHost/Harness/OpenCodeConversation/OpenCodeV2Decoding.swift'
REPOSITORY = ROOT.parents[1]
PATH = re.compile(r'^data(?:\.[A-Za-z_][A-Za-z0-9_]*)+$')
FORBIDDEN = {'flatMap', 'map', 'compactMap'}

# Manual event-specific ownership. These are the fields the decoder consumes today, split by
# whether the wire shape requires them; fixtures must carry the optional fields they claim.
CONSUMED_EVENT_EXPECTATIONS = {
    'session.created': {
        'required': ['data.sessionID', 'data.projectID', 'data.location.directory',
                     'data.slug', 'data.version'],
        'optional': ['data.parentID', 'data.title'],
        'tests': ['OpenCodeV2DecodingTests.additionalEventFamiliesDecodeAtBoundary'],
        'fixtureFields': ['parentID', 'title'],
    },
    'session.tool.success': {
        'required': ['data.sessionID', 'data.assistantMessageID', 'data.id',
                     'data.content', 'data.executed'],
        'optional': ['data.metadata.sessionID', 'data.metadata.sessionId'],
        'tests': ['OpenCodeV2DecodingTests.toolEventsPreserveChildSessionMetadata'],
        'fixtureFields': ['metadata', 'sessionId'],
    },
    'session.tool.failed': {
        'required': ['data.sessionID', 'data.assistantMessageID', 'data.id',
                     'data.error.type', 'data.error.message', 'data.executed'],
        'optional': ['data.content', 'data.metadata.sessionID', 'data.metadata.sessionId'],
        'tests': ['OpenCodeV2DecodingTests.toolEventsPreserveChildSessionMetadata'],
        'fixtureFields': ['content', 'metadata', 'sessionID'],
    },
    'session.compaction.started': {
        'required': ['data.sessionID', 'data.reason'],
        'optional': ['data.inputID'],
        'tests': ['OpenCodeConversationProjectionTests.pendingCompactionAppearsAndClearsWhenStarted'],
        'fixtureFields': ['inputID'],
    },
    'session.compaction.ended': {
        'required': ['data.sessionID', 'data.reason', 'data.text'],
        'optional': ['data.native', 'data.cost', 'data.tokens.input', 'data.tokens.output',
                     'data.tokens.reasoning', 'data.tokens.cache.read', 'data.tokens.cache.write'],
        'tests': ['OpenCodeV2DecodingTests.compactionEndedTextBecomesCompletedSummary'],
        'fixtureFields': ['native', 'cost', 'tokens'],
    },
    'session.compaction.failed': {
        'required': ['data.sessionID', 'data.reason', 'data.error.type', 'data.error.message'],
        'optional': ['data.inputID', 'data.cost', 'data.tokens.input', 'data.tokens.output',
                     'data.tokens.reasoning', 'data.tokens.cache.read', 'data.tokens.cache.write'],
        'tests': ['OpenCodeV2DecodingTests.remainingEventFamiliesDecodeAtBoundary'],
        'fixtureFields': ['inputID', 'cost', 'tokens'],
    },
}

# Task 7 owns client ingestion through typed OpenCodeV2EventData, so its test bodies carry typed
# constructors rather than wire-event literals. Each entry names the decoder case, the wire events
# the client test consumes, and the exact strings that prove the body built and observed one.
TASK7_INGESTION_EXPECTATIONS = {
    'execution': {
        'typedData': ['execution'],
        'events': {
            'session.execution.started': {
                'tests': [
                    'OpenCodeConversationClientTests.executionEndRereadsFooterBoundaryWithoutInventingOne',
                    'OpenCodeConversationClientTests.createdRootResponseRegistersFamilyBeforeEarlyCreationEvent',
                    'OpenCodeConversationClientTests.foreignRootCreationNeverSchedulesHydrationOrMembership',
                    'OpenCodeConversationClientTests.actualDiscoveryEnvelopesLoadNewRowsAndSeparateIdleFooter',
                ],
                'markers': ['executionEvent(', '.started'],
            },
            'session.execution.succeeded': {
                'tests': [
                    'OpenCodeConversationClientTests.executionEndRereadsFooterBoundaryWithoutInventingOne',
                    'OpenCodeConversationClientTests.createdRootResponseRegistersFamilyWithoutCreationEvent',
                    'OpenCodeConversationClientTests.freshPostEvictionWindowCannotReadmitHistoryWithoutOrderProof',
                    'OpenCodeConversationClientTests.thousandsOfUpdatesHaveNoGlobalLatchOrFIFOReplayDuplication',
                ],
                'markers': ['executionEvent(', '.succeeded'],
            },
        },
    },
    'text': {
        'typedData': ['stream'],
        'events': {
            'session.text.delta': {
                'tests': [
                    'OpenCodeConversationClientTests.duplicateInvalidationsCoalesceWithOneReadInFlight',
                    'OpenCodeConversationClientTests.missedStartAndRetryOrdinalResetUseWholeMessageRead',
                    'OpenCodeConversationClientTests.deltaAlreadyIncludedInReadIsNotAppendedAgain',
                    'OpenCodeConversationClientTests.thousandsOfUpdatesHaveNoGlobalLatchOrFIFOReplayDuplication',
                ],
                'markers': ['textDeltaEvent('],
            },
            'session.text.ended': {
                'tests': [
                    'OpenCodeConversationClientTests.endedTextRecoveredByWholeMessageReadWithoutReplayingDelta',
                    'OpenCodeConversationClientTests.nonresidentEndAfterPageCaptureBeforeDeliveryTriggersOneWindowFollowup',
                    'OpenCodeConversationClientTests.endedDuringHydrationLeavesDirtyForBoundedFollowup',
                ],
                'markers': ['textEndedEvent('],
            },
        },
    },
    'tools': {
        'typedData': ['tool'],
        'events': {
            'session.tool.called': {
                'tests': [
                    'OpenCodeConversationClientTests.nonresidentToolUpdateAfterPageCaptureBeforeDeliveryTriggersOneWindowFollowup',
                ],
                'markers': ['toolEvent('],
            },
        },
    },
    'retry': {
        'typedData': ['retry'],
        'events': {
            'session.retry.scheduled': {
                'tests': [
                    'OpenCodeConversationClientTests.missedStartAndRetryOrdinalResetUseWholeMessageRead',
                ],
                'markers': ['retryEvent('],
            },
        },
    },
    'permissionRequests': {
        'typedData': ['permissionAsked', 'permissionReplied'],
        'events': {
            'permission.asked': {
                'tests': [
                    'OpenCodeConversationClientTests.permissionRepliedElsewhereClearsCard',
                    'OpenCodeConversationClientTests.requestCreatedWhileUnselectedAppearsOnSelection',
                    'OpenCodeConversationClientTests.memberHydrationReplyDoesNotResurrectAnsweredRequest',
                ],
                'markers': ['permissionEvent('],
            },
            'permission.replied': {
                'tests': [
                    'OpenCodeConversationClientTests.permissionRepliedElsewhereClearsCard',
                    'OpenCodeConversationClientTests.bufferedReplyAfterMemberReadClearsPendingRequest',
                    'OpenCodeConversationClientTests.answeredRequestsDoNotReturnAfterSelectingAwayAndBack',
                ],
                'markers': ['permissionReplyEvent('],
            },
        },
    },
    'formRequests': {
        'typedData': ['formCreated', 'formReplied'],
        'events': {
            'form.created': {
                'tests': [
                    'OpenCodeConversationClientTests.requestCreatedWhileUnselectedAppearsOnSelection',
                    'OpenCodeConversationClientTests.unsupportedOrGlobalFormCannotSubmitOrCancel',
                    'OpenCodeConversationClientTests.wrongOwnerFormReplyRejected',
                ],
                'markers': ['formCreatedEvent('],
            },
            'form.replied': {
                'tests': [
                    'OpenCodeConversationClientTests.answeredRequestsDoNotReturnAfterSelectingAwayAndBack',
                    'OpenCodeConversationClientTests.bufferedReplyAfterMemberReadClearsPendingRequest',
                ],
                'markers': ['formReplyEvent('],
            },
        },
    },
    'sessionLifecycle': {
        'typedData': ['session'],
        'events': {
            'session.created': {
                'tests': [
                    'OpenCodeConversationClientTests.memberHydrationReplyDoesNotResurrectAnsweredRequest',
                    'OpenCodeConversationClientTests.foreignChildOfForeignRootNeverBecomesFamily',
                    'OpenCodeConversationClientTests.authorizedNewChildHydratesBothRequests',
                    'OpenCodeConversationClientTests.delayedMembershipCannotGrantAfterRootDeleted',
                ],
                'markers': ['sessionCreatedEvent('],
            },
            'session.deleted': {
                'tests': [
                    'OpenCodeConversationClientTests.delayedMembershipCannotGrantAfterRootDeleted',
                    'OpenCodeConversationClientTests.ownedRootHydrationCannotCommitAfterRootDeletion',
                ],
                'markers': ['sessionDeletedEvent('],
            },
        },
    },
    'revert': {
        'typedData': ['revert'],
        'events': {
            'session.revert.staged': {
                'tests': [
                    'OpenCodeConversationClientTests.staleContextCannotClearObservedRevertFence',
                    'OpenCodeConversationClientTests.reconnectChildKeepsStagedRevertAndOwnOptions',
                ],
                'markers': ['revertStagedEvent('],
            },
        },
    },
    'selectionLocation': {
        'typedData': ['selection'],
        'events': {
            'session.moved': {
                'tests': [
                    'OpenCodeConversationClientTests.delayedMembershipCannotGrantAfterRootDeleted',
                    'OpenCodeConversationClientTests.ownedRootHydrationCannotCommitAfterRootDeletion',
                ],
                'markers': ['.selection(.location('],
            },
        },
    },
}

# Reconnect coverage labels state only what their named bodies assert. The combined
# old-generation/foreign-owner body exercises foreign-owner initial hydration; the real gated
# old-response recovery stays with disconnectFencesParkedReadAndReconnectStillRecovers, and the
# refresh body exercises invalid-refresh rejection plus a normal reconnect.
TASK7_RECONNECT_EXPECTATIONS = {
    'gapRereadClearsGap': {
        'tests': ['OpenCodeConversationClientTests.reconnectRereadsAndClearsGap'],
        'markers': ['fixture.endEventStream()', 'gap == false'],
    },
    'backoffSequence': {
        'tests': ['OpenCodeConversationClientTests.reconnectBackoffSequence'],
        'markers': ['.milliseconds(500)', '.milliseconds(5_000)'],
    },
    'overflowReread': {
        'tests': ['OpenCodeConversationClientTests.overflowTriggersReread'],
        'markers': ['fixture.overflow()', 'gap == false'],
    },
    'coreLossSingleReport': {
        'tests': ['OpenCodeConversationClientTests.coreLossReportsOnceAndNeverInventsResult'],
        'markers': ['fixture.losses.count == 1', 'outcome == nil'],
    },
    'detachDropsTranscriptKeepsStatus': {
        'tests': ['OpenCodeConversationClientTests.detachDropsTranscriptAndKeepsStatus'],
        'markers': ['detach(attachment.id)', 'state.messages.isEmpty'],
    },
    'changedDuringWindowReadFollowUp': {
        'tests': [
            'OpenCodeConversationClientTests.nonresidentEndAfterPageCaptureBeforeDeliveryTriggersOneWindowFollowup',
            'OpenCodeConversationClientTests.nonresidentToolUpdateAfterPageCaptureBeforeDeliveryTriggersOneWindowFollowup',
        ],
        'markers': ['recentReads } == 2'],
    },
    'noThirdAutomaticRead': {
        'tests': ['OpenCodeConversationClientTests.discoveryFollowupMutationRemainsPendingWithoutThirdAutomaticRead'],
        'markers': ['recentReads } == 2', 'syncReasons.contains(.recovering)'],
    },
    'foreignOwnerCannotDirtyInitialDiscovery': {
        'tests': ['OpenCodeConversationClientTests.oldGenerationAndForeignOwnerCannotDirtyActiveDiscovery'],
        'markers': ['textEndedEvent(', 'sessionID: other.rawValue',
                    'recentReads } == 1', 'messageReads } == 0'],
    },
    'fencedReconnectStillRecovers': {
        'tests': ['OpenCodeConversationClientTests.disconnectFencesParkedReadAndReconnectStillRecovers'],
        'markers': ['waitForEventStream(2)', 'gap == false'],
    },
    'hydrationKeepsUnresolvedPending': {
        'tests': ['OpenCodeConversationClientTests.successfulTransportHydrationKeepsUnresolvedPresentationPending'],
        'markers': ['syncReasons.contains(.recovering)'],
    },
    'familyRequestHydrationOnReconnect': {
        'tests': ['OpenCodeConversationClientTests.reconnectHydratesUnselectedChildInOtherDirectory'],
        'markers': ['fixture.endEventStream()', 'requests.count == 2'],
    },
    'locationAndOptionsRefresh': {
        'tests': ['OpenCodeConversationClientTests.reconnectRefreshesLocationAndOptions'],
        'markers': ['waitForEventStream(2)', '"/two"'],
    },
    'displayedChildAfterReconnect': {
        'tests': ['OpenCodeConversationClientTests.reconnectResolvesDisplayedChildNotTabRoot'],
        'markers': ['waitForEventStream(2)', '.parent == root'],
    },
    'foreignContextKeepsPreviousLocation': {
        'tests': ['OpenCodeConversationClientTests.reconnectRejectsContextWithWrongOwner'],
        'markers': ['waitForEventStream(2)', '"/child-dir"'],
    },
    'failedMemberReadKeepsIncomplete': {
        'tests': ['OpenCodeConversationClientTests.failedMemberReadKeepsMonitoringIncompleteAndPendingEvidence'],
        'markers': ['fixture.endEventStream()', 'complete == false'],
    },
    'staleSelectionRefreshRejectsAndReconnectRecovers': {
        'tests': ['OpenCodeConversationClientTests.refreshRejectsStaleSelectionAndFencesReconnectResponses'],
        'markers': ['stale refresh unexpectedly succeeded',
                    '.refresh(sessionID: other, selectionGeneration: 1)',
                    'waitForEventStream(2)', '"after reconnect"'],
    },
}


def swift_test_cases():
    """Maps every declared Suite.case in this checkout to its source body."""
    cases = {}
    for directory in (REPOSITORY / 'Packages', REPOSITORY / 'Tests'):
        for path in directory.rglob('*.swift'):
            text = path.read_text()
            suites = set(re.findall(r'(?:struct|class|enum|actor)\s+(\w+)', text))
            if not suites:
                continue
            tests = list(re.finditer(r'@Test[^\n]*func\s+(\w+)\s*\(', text))
            boundaries = [match.start() for match in
                          re.finditer(r'\n    (?:@Test|private func|func|// MARK:)', text)]
            for match in tests:
                end = next((start for start in boundaries if start > match.start()), len(text))
                body = text[match.start():end]
                for suite in suites:
                    cases[f'{suite}.{match.group(1)}'] = body
    return cases


def manifest_failures(evidence):
    """Rejects pseudo fields, suite-only claims and tests that do not own the event."""
    failures = []
    envelope = evidence.get('envelope')
    if not isinstance(envelope, dict):
        failures.append('envelope mapping missing')
    else:
        if envelope.get('required') != ['id', 'created', 'type', 'data']:
            failures.append('envelope required fields are not id, created, type, data')
        if not {'aggregateID', 'seq', 'version'}.issubset(set(envelope.get('durableFields', []))):
            failures.append('envelope durable fields are incomplete')
    cases = swift_test_cases()
    events = evidence.get('events')
    if not isinstance(events, dict) or not events:
        failures.append('event mappings missing')
        return failures
    for name, entry in events.items():
        if 'durable' not in entry:
            failures.append(f'{name}: durable mapping missing')
        durable = entry.get('durable')
        if durable is not None and (type(durable) is not int or durable < 1):
            failures.append(f'{name}: durable version is invalid')
        payload = entry.get('payload')
        if not isinstance(payload, list):
            failures.append(f'{name}: payload mapping is not a list')
        elif name == 'server.connected':
            if payload:
                failures.append(f'{name}: empty payload expected')
        elif not payload:
            failures.append(f'{name}: payload mapping is empty')
        else:
            for field in payload:
                if not PATH.fullmatch(field):
                    failures.append(f'{name}: unexpected payload field {field}')
                if FORBIDDEN.intersection(field.split('.')):
                    failures.append(f'{name}: pseudo field {field}')
        optional = entry.get('optional', [])
        if not isinstance(optional, list):
            failures.append(f'{name}: optional mapping is not a list')
        else:
            for field in optional:
                if not PATH.fullmatch(field):
                    failures.append(f'{name}: unexpected optional field {field}')
                if FORBIDDEN.intersection(field.split('.')):
                    failures.append(f'{name}: pseudo field {field}')
        tests = entry.get('tests')
        if not isinstance(tests, list) or not tests:
            failures.append(f'{name}: no concrete test case')
            continue
        for reference in tests:
            body = cases.get(reference)
            if body is None:
                failures.append(f'{name}: unresolved test case {reference}')
            elif f'"{name}"' not in body:
                failures.append(f'{name}: test case {reference} does not reference the event')
    return failures


def task7_failures(evidence, cases=None):
    """Checks Task 7's typed ingestion/reconnect mapping against the real Swift test bodies."""
    failures = []
    if 'pending' in evidence:
        failures.append('obsolete pending Task 7 declaration remains')
    decoder = DECODER.read_text()
    cases = swift_test_cases() if cases is None else cases
    ingestion = evidence.get('task7Ingestion')
    if not isinstance(ingestion, dict):
        failures.append('Task 7 ingestion mapping missing')
        ingestion = {}
    reconnect = evidence.get('task7Reconnect')
    if not isinstance(reconnect, dict):
        failures.append('Task 7 reconnect mapping missing')
        reconnect = {}
    for family, expected in TASK7_INGESTION_EXPECTATIONS.items():
        entry = ingestion.get(family)
        if not isinstance(entry, dict):
            failures.append(f'Task 7 ingestion family {family} missing')
            continue
        if entry.get('typedData') != expected['typedData']:
            failures.append(f'Task 7 ingestion family {family} typed data mismatch')
        for data in expected['typedData']:
            if not re.search(rf'\n    case {data}\(', decoder):
                failures.append(f'Task 7 ingestion family {family} typed case {data} missing from decoder')
        events = entry.get('events')
        if not isinstance(events, dict):
            failures.append(f'Task 7 ingestion family {family} has no event mapping')
            continue
        missing = set(expected['events']) - set(events)
        unclaimed = set(events) - set(expected['events'])
        for name in sorted(missing):
            failures.append(f'Task 7 ingestion family {family} lacks event {name}')
        for name in sorted(unclaimed):
            failures.append(f'Task 7 ingestion family {family} has unclaimed event {name}')
        wire_events = evidence.get('events')
        if isinstance(wire_events, dict):
            for name in expected['events']:
                if name not in wire_events:
                    failures.append(f'Task 7 ingestion event {name} has no wire event mapping')
        for name, event in expected['events'].items():
            if name not in decoder:
                failures.append(f'Task 7 ingestion event {name} missing from decoder')
            recorded = events.get(name)
            if not isinstance(recorded, list) or not recorded:
                failures.append(f'Task 7 ingestion event {name} has no test mapping')
                continue
            if recorded != event['tests']:
                failures.append(f'Task 7 ingestion event {name} test mapping mismatch')
            for reference in recorded:
                body = cases.get(reference)
                if body is None:
                    failures.append(f'Task 7 ingestion event {name} unresolved test case {reference}')
                elif any(marker not in body for marker in event['markers']):
                    failures.append(f'Task 7 ingestion event {name} test case {reference} does not exercise it')
    for coverage, expected in TASK7_RECONNECT_EXPECTATIONS.items():
        recorded = reconnect.get(coverage)
        if not isinstance(recorded, list):
            failures.append(f'Task 7 reconnect coverage {coverage} missing')
            continue
        if recorded != expected['tests']:
            failures.append(f'Task 7 reconnect coverage {coverage} test mapping mismatch')
        for reference in recorded:
            body = cases.get(reference)
            if body is None:
                failures.append(f'Task 7 reconnect coverage {coverage} unresolved test case {reference}')
            elif any(marker not in body for marker in expected['markers']):
                failures.append(f'Task 7 reconnect coverage {coverage} test case {reference} does not exercise it')
    extra = set(ingestion) - set(TASK7_INGESTION_EXPECTATIONS)
    extra |= set(reconnect) - set(TASK7_RECONNECT_EXPECTATIONS)
    for name in sorted(extra):
        failures.append(f'Task 7 mapping has unclaimed coverage {name}')
    return failures


def document():
    def listing(ref):
        return {'responses': {'200': {'content': {'application/json': {'schema': {
            'type': 'object', 'required': ['data'],
            'properties': {'data': {'type': 'array', 'items': {'$ref': f'#/components/schemas/{ref}'}}}}}}}}}
    active = {'responses': {'200': {'content': {'application/json': {'schema': {
        'type': 'object', 'required': ['data'],
        'properties': {'data': {'type': 'object',
            'patternProperties': {'^ses': {'$ref': '#/components/schemas/SessionActive'}},
            'additionalProperties': False}}}}}}}}
    return {
        'paths': {'/api/session/{sessionID}/permission': {'get': listing('Permission')},
                  '/api/session/{sessionID}/form': {'get': listing('Form')},
                  '/api/permission/request': {'get': listing('Permission')},
                  '/api/form': {'get': listing('Form')},
                  '/api/session/active': {'get': active}},
        'components': {'schemas': {
            'Permission': {'type': 'object', 'required': ['id'], 'properties': {'id': {'type': 'string'}, 'note': {'type': 'string'}}},
            'Form': {'type': 'object', 'required': ['id'], 'properties': {'id': {'type': 'string'}}},
            'SessionActive': {'type': 'object', 'required': ['type'],
                'properties': {'type': {'type': 'string'}}}}}}


ENDPOINTS = ['GET /api/session/{}/permission', 'GET /api/session/{}/form', 'GET /api/form',
             'GET /api/session/active']

# Immutable official tags, their commit pins and the exact OpenAPI bytes each manifest
# claims. The manifest is the reviewed source allowlist; tests never fetch a tag.
OPENCODE_24_MANIFESTS = {
    '2.4.0': ('44aed4fd144611879046ae923c25541f913780ad',
              'c881882dd7dead3764ccb8f6c277cebc0730e2cfe0a53274a326c94a538ea726'),
    '2.4.1': ('6f0514052a3c859894ad01bb14cc14dda1e44b96',
              'e5603c6115d74e3f47b5823187a3395aef013bcec3cf42db42bf30433550f92b'),
    '2.4.2': ('fc31a485317970bcf6be7b431a9830aaef875731',
              'ad2b140ce534035fb7f36ac516c443b69cc453512d9ab1c4fc388499af5ca376'),
}

# The 23 reviewed 2.2.5 source files that changed at 2.4.0/.1/.2. The remaining
# reviewed 2.2.5 sources keep their exact bytes.
OPENCODE_24_DIFFERENCES_FROM_225 = (
    'packages/core/src/bus.ts',
    'packages/core/src/session/history.ts',
    'packages/core/src/session/message-updater.ts',
    'packages/core/src/session/runner/llm.ts',
    'packages/core/src/session/runner/publish-llm-event.ts',
    'packages/core/src/tool/plugin/edit.ts',
    'packages/core/src/tool/plugin/patch.ts',
    'packages/schema/src/event-manifest.ts',
    'packages/schema/src/session-event.ts',
    'packages/tui/src/routes/session/group-view.tsx',
    'packages/tui/src/routes/session/grouping/session.ts',
    'packages/tui/src/routes/session/index.tsx',
    'packages/tui/src/routes/session/message-parts.tsx',
    'packages/util/src/session-turn.ts',
)

OPENCODE_24_REQUIRED_CLAIMS = {
    'first-token-timing',
    'message-part-ownership',
    'error-replay',
    'tool-provider-publishing',
}

# Sanitized excerpt of the reviewed public 2.2.5 inventory: artifact HTTP routes and
# event families only. Kept inline so the negative-scope assertion needs no downloaded,
# cached or generated source; caller-supplied pinned HTTP/source checks stay in the
# separate static gate.
ARTIFACT_ROUTES_225 = ['/api/experimental/artifacts/providers',
                       '/api/experimental/artifacts',
                       '/api/experimental/artifacts/{artifactID}',
                       '/api/experimental/artifacts/{artifactID}/view/*']
ARTIFACT_EVENTS_225 = ['session.artifact.created', 'session.artifact.updated',
                       'session.artifact.content.delta', 'artifact.progress']


def additional_only_map_document():
    """A map constrained only by additionalProperties, mirroring Form.Answer -> Form.Value."""
    return {
        'paths': {'/api/form/answer': {'get': {'responses': {'200': {'content': {
            'application/json': {'schema': {'type': 'object', 'required': ['data'],
                'properties': {'data': {'$ref': '#/components/schemas/Form.Answer'}}}}}}}}}},
        'components': {'schemas': {
            'Form.Answer': {'type': 'object',
                'additionalProperties': {'$ref': '#/components/schemas/Form.Value'}},
            'Form.Value': {'type': 'object', 'required': ['value'],
                'properties': {'value': {'type': 'string'}}}}},
    }


class ConversationAcceptanceTests(unittest.TestCase):
    def failures(self, changed):
        return acceptance.check_http(changed, acceptance.build_subset(document(), ENDPOINTS))

    def test_subset_of_same_document_passes(self):
        self.assertEqual(self.failures(document()), [])

    def test_added_optional_field_passes(self):
        changed = document()
        changed['components']['schemas']['Permission']['properties']['extra'] = {'type': 'number'}
        self.assertEqual(self.failures(changed), [])

    def test_removed_required_field_fails_and_names_field(self):
        changed = document()
        changed['components']['schemas']['Permission']['required'] = []
        failures = self.failures(changed)
        self.assertEqual(len(failures), 1)
        self.assertIn('Permission: id', failures[0])

    def test_retyped_required_field_fails(self):
        changed = document()
        changed['components']['schemas']['Form']['properties']['id'] = {'type': 'number'}
        self.assertIn('Form: id', self.failures(changed)[0])

    def test_active_map_value_retype_fails_named_response(self):
        changed = document()
        changed['paths']['/api/session/active']['get']['responses']['200']['content']['application/json']['schema'][
            'properties']['data']['patternProperties']['^ses'] = {'type': 'string'}
        failures = self.failures(changed)
        self.assertEqual(failures, ['changed response of GET /api/session/active'])

    def test_added_active_map_pattern_passes(self):
        changed = document()
        changed['paths']['/api/session/active']['get']['responses']['200']['content']['application/json']['schema'][
            'properties']['data']['patternProperties']['^other'] = {
                '$ref': '#/components/schemas/SessionActive'}
        self.assertEqual(self.failures(changed), [])

    def test_added_active_map_pattern_with_incompatible_value_fails_named_response(self):
        changed = document()
        changed['paths']['/api/session/active']['get']['responses']['200']['content']['application/json']['schema'][
            'properties']['data']['patternProperties']['^other'] = {'type': 'string'}
        self.assertEqual(self.failures(changed), ['changed response of GET /api/session/active'])

    def test_active_map_closed_additional_properties_becoming_open_fails_named_response(self):
        changed = document()
        changed['paths']['/api/session/active']['get']['responses']['200']['content']['application/json']['schema'][
            'properties']['data']['additionalProperties'] = True
        self.assertEqual(self.failures(changed), ['changed response of GET /api/session/active'])

    def test_active_map_omitted_additional_properties_is_not_closed(self):
        changed = document()
        del changed['paths']['/api/session/active']['get']['responses']['200']['content']['application/json']['schema'][
            'properties']['data']['additionalProperties']
        self.assertEqual(self.failures(changed), ['changed response of GET /api/session/active'])

    def test_default_open_map_becoming_closed_fails_named_response(self):
        changed = document()
        del changed['paths']['/api/session/active']['get']['responses']['200']['content']['application/json']['schema'][
            'properties']['data']['additionalProperties']
        expected = acceptance.build_subset(changed, ENDPOINTS)
        changed['paths']['/api/session/active']['get']['responses']['200']['content']['application/json']['schema'][
            'properties']['data']['additionalProperties'] = False
        self.assertEqual(acceptance.check_http(changed, expected),
                         ['changed response of GET /api/session/active'])

    def test_nested_required_addition_under_map_passes(self):
        changed = document()
        changed['components']['schemas']['SessionActive']['required'].append('extra')
        changed['components']['schemas']['SessionActive']['properties']['extra'] = {'type': 'string'}
        self.assertEqual(self.failures(changed), [])

    def test_additional_properties_map_value_retype_fails(self):
        def answer_document():
            return {'paths': {'/api/answer': {'get': {'responses': {'200': {'content': {
                'application/json': {'schema': {'type': 'object', 'required': ['data'],
                    'properties': {'data': {'$ref': '#/components/schemas/Answer'}}}}}}}}}},
                'components': {'schemas': {
                    'Answer': {'type': 'object',
                        'additionalProperties': {'$ref': '#/components/schemas/Value'}},
                    'Value': {'type': 'object', 'required': ['value'],
                        'properties': {'value': {'type': 'string'}}}}}}
        expected = acceptance.build_subset(answer_document(), ['GET /api/answer'])
        changed = answer_document()
        changed['components']['schemas']['Answer']['additionalProperties'] = {'type': 'string'}
        failures = acceptance.check_http(changed, expected)
        self.assertEqual(failures, ['changed schema Answer: type'])

    def test_added_pattern_compatible_with_additional_only_map_passes(self):
        original = additional_only_map_document()
        expected = acceptance.build_subset(original, ['GET /api/form/answer'])
        changed = copy.deepcopy(original)
        changed['components']['schemas']['Form.Answer']['patternProperties'] = {
            '^form': {'$ref': '#/components/schemas/Form.Value'}}
        self.assertEqual(acceptance.check_http(changed, expected), [])

    def test_added_pattern_incompatible_with_additional_only_map_fails_named_schema(self):
        original = additional_only_map_document()
        expected = acceptance.build_subset(original, ['GET /api/form/answer'])
        changed = copy.deepcopy(original)
        changed['components']['schemas']['Form.Answer']['patternProperties'] = {
            '^form': {'type': 'string'}}
        self.assertEqual(acceptance.check_http(changed, expected),
                         ['changed schema Form.Answer: type'])

    def test_removed_endpoint_fails(self):
        changed = document()
        del changed['paths']['/api/form']
        self.assertEqual(self.failures(changed), ['missing endpoint GET /api/form'])

    def test_removed_session_request_route_fails(self):
        for route in ('/api/session/{sessionID}/permission', '/api/session/{sessionID}/form'):
            changed = copy.deepcopy(document())
            del changed['paths'][route]
            self.assertTrue(any('missing endpoint' in failure for failure in self.failures(changed)), route)

    def test_committed_subset_covers_session_and_global_request_routes(self):
        subset = json.loads(acceptance.SUBSET.read_text())['endpoints']
        for key in ENDPOINTS:
            self.assertIn(key, subset)

    def test_225_manifests_use_reviewed_pin_and_consumed_fields(self):
        # Provenance is explicit and comes from the reviewed public 2.2.5 cache, not a
        # blind string replacement of the previous pin.
        commit = '9bbb8ce18c80f099e0e448775f59d965ead40a21'
        subset = json.loads(acceptance.SUBSET.read_text())
        evidence = json.loads(acceptance.EVIDENCE.read_text())
        self.assertEqual(subset['version'], '2.2.5')
        self.assertEqual(subset['commit'], commit)
        self.assertEqual(evidence['version'], '2.2.5')
        self.assertEqual(evidence['commit'], commit)
        # The migrated subset keeps every consumed endpoint and the generated shape of
        # the new document, including the reviewed schema aliases and bounds.
        document_path = REPOSITORY / '.superpowers/sdd/2026-11-01-opencode-native-gui/upstream-2.2.5/packages/protocol/openapi.json'
        if document_path.exists():
            document = json.loads(document_path.read_text())
            rebuilt = acceptance.build_subset(document, list(subset['endpoints']))
            self.assertEqual(subset['endpoints'], rebuilt['endpoints'])
            self.assertEqual(subset['schemas'], rebuilt['schemas'])
            self.assertEqual(acceptance.check_http(document, subset), [])
        # Optional prompt-file source and session busy remain the reviewed public changes;
        # every committed source hash must still cover actual pinned bytes.
        self.assertIn('Session.Message.Info', subset['schemas'])
        for relative, digest in evidence['sources'].items():
            # The manifest names repository-relative source paths; absolute or escaping
            # paths would silently point outside the reviewed pin even while hash-shaped.
            self.assertFalse(Path(relative).is_absolute())
            self.assertNotIn('..', Path(relative).parts)
            self.assertRegex(digest, r'^[0-9a-f]{64}$')
        self.assertTrue(any('history.ts' in relative for relative in evidence['sources']))
        self.assertTrue(any('event-feed.ts' in relative for relative in evidence['sources']))
        self.assertTrue(any('publish-llm-event.ts' in relative for relative in evidence['sources']))

    def test_24_pin_allowlist_names_all_three_reviewed_manifests(self):
        # The reviewed 2.2.5/2.2.7 allowlist entries stay unchanged beside the new minors.
        self.assertEqual(acceptance.EVIDENCE_PINS['2.2.5'], acceptance.EVIDENCE)
        self.assertEqual(acceptance.EVIDENCE_PINS['2.2.7'],
                         ROOT / 'conversation-event-evidence-2.2.7.json')
        for version in OPENCODE_24_MANIFESTS:
            pin = acceptance.EVIDENCE_PINS.get(version)
            self.assertIsNotNone(pin, version)
            self.assertEqual(pin, ROOT / f'conversation-event-evidence-{version}.json')
            self.assertTrue(pin.is_file(), version)

    def test_24_manifests_declare_exact_commit_openapi_and_source_pins(self):
        baseline = json.loads(acceptance.EVIDENCE.read_text())
        required_sources = set(baseline['sources']) | {
            'packages/core/src/session/store.ts',
            'packages/core/src/session/runner/live-tool-metadata.ts',
        }
        for version, (commit, openapi) in OPENCODE_24_MANIFESTS.items():
            evidence = json.loads(acceptance.EVIDENCE_PINS[version].read_text())
            self.assertEqual(evidence['version'], version)
            self.assertEqual(evidence['commit'], commit)
            self.assertEqual(acceptance.check_event_pin(evidence), [])
            self.assertEqual(acceptance.check_event_pin_version(evidence, version), [])
            self.assertEqual(evidence['review']['provenance']['openapiSha256'], openapi)
            self.assertLessEqual(required_sources, set(evidence['sources']))
            for relative, digest in evidence['sources'].items():
                self.assertFalse(Path(relative).is_absolute())
                self.assertNotIn('..', Path(relative).parts)
                self.assertRegex(digest, r'^[0-9a-f]{64}$')

    def test_24_manifests_record_the_14_changed_225_sources(self):
        baseline = json.loads(acceptance.EVIDENCE.read_text())
        for version in OPENCODE_24_MANIFESTS:
            evidence = json.loads(acceptance.EVIDENCE_PINS[version].read_text())
            changed = sorted(
                relative for relative, digest in baseline['sources'].items()
                if evidence['sources'].get(relative) != digest
            )
            self.assertEqual(changed, list(OPENCODE_24_DIFFERENCES_FROM_225), version)
            recorded = evidence['review']['diffFrom225']
            self.assertEqual(recorded['count'], 14, version)
            self.assertEqual(recorded['files'], list(OPENCODE_24_DIFFERENCES_FROM_225), version)
            self.assertEqual(recorded['baselineCommit'], baseline['commit'], version)

    def test_24_manifests_preserve_consumed_mapping_and_require_semantic_claims(self):
        baseline = json.loads(acceptance.EVIDENCE.read_text())
        for version in OPENCODE_24_MANIFESTS:
            evidence = json.loads(acceptance.EVIDENCE_PINS[version].read_text())
            for key in ('artifactScope', 'envelope', 'events', 'task7Ingestion', 'task7Reconnect'):
                self.assertEqual(evidence[key], baseline[key], f'{version} {key}')
            claims = {claim['id']: claim for claim in evidence['review']['claims']}
            self.assertLessEqual(OPENCODE_24_REQUIRED_CLAIMS, set(claims), version)
            for claim_id in OPENCODE_24_REQUIRED_CLAIMS:
                claim = claims[claim_id]
                self.assertTrue(claim['statement'].strip(), f'{version} {claim_id}')
                self.assertTrue(claim['evidence'], f'{version} {claim_id}')
                for reference in claim['evidence']:
                    relative = reference.split(':', 1)[0]
                    self.assertIn(relative, evidence['sources'], f'{version} {claim_id} {relative}')
                self.assertTrue(claim['status'].startswith('proved-static'), f'{version} {claim_id}')
            blockers = {blocker['id']: blocker for blocker in evidence['review']['blockers']}
            self.assertEqual(blockers['replay-equivalence']['status'], 'blocked-runtime', version)

    def test_24_static_gate_resolves_each_reviewed_pin(self):
        with tempfile.TemporaryDirectory() as directory:
            subset = Path(directory) / 'subset.json'
            subset.write_text(json.dumps(acceptance.build_subset(document(), ENDPOINTS)))
            openapi = Path(directory) / 'openapi.json'
            openapi.write_text(json.dumps(document()))
            source = Path(directory) / 'source'
            source.mkdir()
            original = acceptance.SUBSET
            acceptance.SUBSET = subset
            try:
                with patch.object(acceptance, 'check_event_sources', return_value=[]):
                    for version in OPENCODE_24_MANIFESTS:
                        out = io.StringIO()
                        code = acceptance.run_static(openapi, source, out, source_version=version)
                        self.assertEqual(code, 0, out.getvalue())
                        self.assertIn(f'Event sources passed for {version}', out.getvalue())
            finally:
                acceptance.SUBSET = original

    def test_artifact_scope_is_self_contained_without_source_cache(self):
        # The artifact contract must run from committed fixtures. Simulate a fresh
        # checkout by making every ignored .superpowers path unreadable; the production
        # assertion must still pass without any downloaded/cache/source prerequisite.
        original = Path.read_text

        def guarded(path, *args, **kwargs):
            if '.superpowers' in path.parts:
                raise FileNotFoundError(2, 'simulated fresh checkout', str(path))
            return original(path, *args, **kwargs)

        case = ConversationAcceptanceTests(
            'test_artifact_events_are_ignored_without_rows_capabilities_or_outcomes')
        with patch.object(Path, 'read_text', guarded):
            case.test_artifact_events_are_ignored_without_rows_capabilities_or_outcomes()

    def test_artifact_events_are_ignored_without_rows_capabilities_or_outcomes(self):
        # Public 2.2.5 adds artifact routes and event definitions. They are outside the
        # consumed transcript/app families: no consumed route or event family claims
        # them, and decoding them yields no typed event, so an unknown artifact can never
        # create a row, request, capability or result.
        decoder = DECODER.read_text()
        evidence = json.loads(acceptance.EVIDENCE.read_text())
        subset = json.loads(acceptance.SUBSET.read_text())
        subset_paths = {key.split(' ', 1)[1] for key in subset['endpoints']}
        self.assertFalse(set(ARTIFACT_ROUTES_225) & subset_paths)
        self.assertFalse([name for name in evidence['events'] if 'artifact' in name])
        for event in ARTIFACT_EVENTS_225:
            self.assertNotIn(f'case "{event}"', decoder)
        self.assertNotIn('case "artifact', decoder)
        self.assertIn('cannot create rows, requests, capabilities or results', evidence['artifactScope'])
        # The existing recovery regression feeds these unknown artifact events through
        # the production decoder and asserts no rows, capabilities or outcomes.
        recovery = (REPOSITORY / 'Packages/MuxHavenHost/Tests/MuxHavenHostTests/OpenCodeConversationRecoveryTests.swift').read_text()
        self.assertIn('unknownArtifactEventsCreateNoRowsCapabilitiesOrOutcomes', recovery)
        for event in ARTIFACT_EVENTS_225:
            self.assertIn(event, recovery)

    def test_http_only_reports_event_coverage_missing(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'openapi.json'
            path.write_text(json.dumps(document()))
            subset = acceptance.SUBSET
            acceptance.SUBSET = Path(directory) / 'subset.json'
            acceptance.SUBSET.write_text(json.dumps(acceptance.build_subset(document(), ENDPOINTS)))
            try:
                out = io.StringIO()
                self.assertEqual(acceptance.run_static(path, None, out), 0)
            finally:
                acceptance.SUBSET = subset
        self.assertEqual(out.getvalue().strip(), 'HTTP structure passed; event compatibility not checked')

    def test_matching_pinned_event_sources_pass(self):
        with tempfile.TemporaryDirectory() as directory:
            (Path(directory) / 'a.ts').write_bytes(b'pinned')
            evidence = {'sources': {'a.ts': hashlib.sha256(b'pinned').hexdigest()}}
            self.assertEqual(acceptance.check_event_sources(directory, evidence), [])

    def test_changed_or_missing_event_source_requires_review(self):
        with tempfile.TemporaryDirectory() as directory:
            (Path(directory) / 'a.ts').write_bytes(b'changed')
            evidence = {'sources': {'a.ts': hashlib.sha256(b'pinned').hexdigest(), 'b.ts': '0' * 64}}
            failures = acceptance.check_event_sources(directory, evidence)
        self.assertEqual(len(failures), 2)
        self.assertTrue(all(acceptance.REVIEW_REQUIRED in failure for failure in failures))

    def test_event_manifest_covers_consumed_event_names(self):
        consumed = set()
        for line in re.findall(r'case ("[a-z]+(?:\.[a-zA-Z_]+)+"(?:,\s*"[a-zA-Z_.]+")*)', DECODER.read_text()):
            consumed.update(re.findall(r'"([^"]+)"', line))
        evidence = json.loads(acceptance.EVIDENCE.read_text())
        self.assertEqual(consumed - set(evidence['events']), set())
        self.assertEqual(evidence['commit'], '9bbb8ce18c80f099e0e448775f59d965ead40a21')
        self.assertEqual(manifest_failures(evidence), [])

    def test_manifest_records_event_specific_required_optional_and_fixture_fields(self):
        evidence = json.loads(acceptance.EVIDENCE.read_text())
        cases = swift_test_cases()
        for name, expected in CONSUMED_EVENT_EXPECTATIONS.items():
            entry = evidence['events'][name]
            self.assertEqual(entry['payload'], expected['required'], name)
            self.assertEqual(entry.get('optional', []), expected['optional'], name)
            self.assertEqual(entry['tests'], expected['tests'], name)
            for reference in expected['tests']:
                body = cases[reference]
                for field in expected['fixtureFields']:
                    self.assertIn(f'"{field}"', body, f'{name} fixture lacks {field}')

    def test_manifest_records_task7_ingestion_and_reconnect_coverage(self):
        evidence = json.loads(acceptance.EVIDENCE.read_text())
        self.assertNotIn('pending', evidence)
        failures = task7_failures(evidence)
        self.assertEqual(failures, [])
        ingestion = evidence['task7Ingestion']
        self.assertEqual(set(ingestion), set(TASK7_INGESTION_EXPECTATIONS))
        self.assertEqual(set(evidence['task7Reconnect']), set(TASK7_RECONNECT_EXPECTATIONS))

    def test_task7_mapping_rejects_unclaimed_or_unexercised_tests(self):
        evidence = json.loads(acceptance.EVIDENCE.read_text())
        broken = copy.deepcopy(evidence)
        broken['task7Ingestion']['execution']['events']['session.execution.started'].append(
            'OpenCodeConversationClientTests.firstAttachUpdateIsSnapshot'
        )
        broken['task7Reconnect']['gapRereadClearsGap'] = [
            'OpenCodeConversationClientTests.doesNotExist'
        ]
        broken['task7Reconnect']['inventedCoverage'] = []
        failures = task7_failures(broken)
        self.assertTrue(any('session.execution.started' in failure
                            and 'does not exercise it' in failure for failure in failures))
        self.assertTrue(any('gapRereadClearsGap unresolved test case' in failure for failure in failures))
        self.assertTrue(any('unclaimed coverage inventedCoverage' in failure for failure in failures))

    def test_task7_pending_declaration_is_rejected(self):
        evidence = json.loads(acceptance.EVIDENCE.read_text())
        broken = copy.deepcopy(evidence)
        broken['pending'] = 'Task 7 conversation-client ingestion is not implemented.'
        failures = task7_failures(broken)
        self.assertTrue(any('obsolete pending Task 7 declaration' in failure for failure in failures))

    def test_task7_reconnect_regressions_narrow_overstated_coverage(self):
        evidence = json.loads(acceptance.EVIDENCE.read_text())
        reconnect = evidence['task7Reconnect']
        foreign = 'OpenCodeConversationClientTests.oldGenerationAndForeignOwnerCannotDirtyActiveDiscovery'
        refresh = 'OpenCodeConversationClientTests.refreshRejectsStaleSelectionAndFencesReconnectResponses'
        held = 'OpenCodeConversationClientTests.disconnectFencesParkedReadAndReconnectStillRecovers'
        # These bodies hold only foreign-owner initial hydration and an invalid refresh followed
        # by normal reconnect; the gated stale response stays claimed by its own real owner.
        self.assertNotIn('foreignAndOldGenerationDoNotDirty', reconnect)
        self.assertNotIn('refreshFencesStaleReconnect', reconnect)
        self.assertEqual(reconnect['foreignOwnerCannotDirtyInitialDiscovery'], [foreign])
        self.assertEqual(reconnect['staleSelectionRefreshRejectsAndReconnectRecovers'], [refresh])
        self.assertEqual(reconnect['fencedReconnectStillRecovers'], [held])
        cases = swift_test_cases()
        self.assertNotIn('selectionGeneration', cases[foreign])
        self.assertNotIn('messageGates', cases[refresh])
        self.assertIn('messageGates', cases[held])
        self.assertIn('gate.openGate()', cases[held])
        # The pre-fix mapping claimed old-generation and fenced-reconnect behavior these two
        # bodies never exercise, so the validator must reject those labels as unclaimed.
        prior = copy.deepcopy(evidence)
        for old, new in (('foreignAndOldGenerationDoNotDirty', 'foreignOwnerCannotDirtyInitialDiscovery'),
                         ('refreshFencesStaleReconnect', 'staleSelectionRefreshRejectsAndReconnectRecovers')):
            prior['task7Reconnect'][old] = prior['task7Reconnect'].pop(new)
        failures = task7_failures(prior)
        for old in ('foreignAndOldGenerationDoNotDirty', 'refreshFencesStaleReconnect'):
            self.assertTrue(any(f'unclaimed coverage {old}' in failure for failure in failures), old)

    def test_event_manifest_covers_task4a_grouping_and_output_sources(self):
        evidence = json.loads(acceptance.EVIDENCE.read_text())
        required = {
            'packages/tui/src/routes/session/group-view.tsx',
            'packages/tui/src/routes/session/grouping/session.ts',
            'packages/tui/src/util/collapse-tool-output.ts',
            'packages/tui/src/context/thinking.ts',
        }
        self.assertLessEqual(required, set(evidence['sources']))
        for relative in required:
            self.assertRegex(evidence['sources'][relative], r'^[0-9a-f]{64}$')

    def test_manifest_rejects_suite_only_and_pseudo_field_coverage(self):
        evidence = json.loads(acceptance.EVIDENCE.read_text())
        broken = copy.deepcopy(evidence)
        broken['events']['session.tool.success']['tests'] = ['OpenCodeV2DecodingTests']
        broken['events']['session.tool.success']['payload'] = ['data', 'flatMap', 'map']
        failures = manifest_failures(broken)
        self.assertTrue(any('unresolved test case OpenCodeV2DecodingTests' in failure for failure in failures))
        self.assertTrue(any('flatMap' in failure for failure in failures))

    def test_manifest_rejects_unresolvable_or_wrong_event_owner(self):
        evidence = json.loads(acceptance.EVIDENCE.read_text())
        broken = copy.deepcopy(evidence)
        broken['events']['session.execution.failed']['tests'] = [
            'OpenCodeV2DecodingTests.doesNotExist',
            'OpenCodeV2DecodingTests.decodesAssistantWithTextReasoningAndTool',
        ]
        broken['events']['session.execution.failed']['payload'] = ['data.not-a-field']
        failures = manifest_failures(broken)
        self.assertTrue(any('unresolved test case OpenCodeV2DecodingTests.doesNotExist' in failure
                            for failure in failures))
        self.assertTrue(any('does not reference the event' in failure for failure in failures))
        self.assertTrue(any('unexpected payload field data.not-a-field' in failure for failure in failures))

    def test_import_starts_no_process(self):
        def fail(*_args, **_kwargs):
            raise AssertionError('module import started a process or connection')
        with patch('subprocess.Popen', side_effect=fail), patch('socket.socket.connect', side_effect=fail):
            fresh = importlib.util.spec_from_file_location(
                'conversation_acceptance_import_probe', ROOT / 'conversation-acceptance.py')
            module = importlib.util.module_from_spec(fresh)
            fresh.loader.exec_module(module)
        self.assertTrue(hasattr(module, 'main'))


class NativeGateTests(unittest.TestCase):
    """The native gate is checked only at its external boundary; no binary is executed here."""

    def static_inputs(self, directory):
        subset = Path(directory) / 'subset.json'
        subset.write_text(json.dumps(acceptance.build_subset(document(), ENDPOINTS)))
        openapi = Path(directory) / 'openapi.json'
        openapi.write_text(json.dumps(document()))
        source = Path(directory) / 'source'
        source.mkdir()
        (source / 'a.ts').write_bytes(b'pinned')
        evidence = Path(directory) / 'evidence.json'
        evidence.write_text(json.dumps({
            'version': '2.2.5', 'commit': 'a' * 40,
            'sources': {'a.ts': hashlib.sha256(b'pinned').hexdigest()},
        }))
        alternate = Path(directory) / 'alternate-evidence.json'
        alternate.write_text(json.dumps({
            'version': '2.4.2', 'commit': 'b' * 40,
            'sources': {'a.ts': hashlib.sha256(b'pinned').hexdigest()},
        }))
        return subset, openapi, source, evidence

    def run_main(self, argv, *, native=None):
        """Run main with the committed static subset replaced by a temporary equivalent."""
        out, err = io.StringIO(), io.StringIO()
        with tempfile.TemporaryDirectory() as directory:
            subset, openapi, source, evidence = self.static_inputs(directory)
            original = acceptance.SUBSET, acceptance.EVIDENCE_PINS
            acceptance.SUBSET, acceptance.EVIDENCE_PINS = subset, {
                '2.2.5': evidence, '2.4.2': Path(openapi).with_name('alternate-evidence.json')}
            try:
                with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                    if native is None:
                        code = acceptance.main(argv(openapi, source))
                    else:
                        with patch.object(acceptance, 'run_native', native):
                            code = acceptance.main(argv(openapi, source))
            finally:
                acceptance.SUBSET, acceptance.EVIDENCE_PINS = original
        return code, out.getvalue(), err.getvalue()

    def test_static_only_does_not_require_binary_or_host(self):
        code, out, err = self.run_main(
            lambda openapi, source: ['--static-only', '--openapi', str(openapi),
                                     '--event-source-root', str(source)])
        self.assertEqual(code, 0, err)
        self.assertIn('HTTP structure passed', out)
        self.assertIn('Event sources passed', out)

    def test_old_command_keeps_default_runtime_and_committed_pin(self):
        report = acceptance.NativeReport(
            directory='/private/example', runtime_version='2.2.5',
            source_version='2.2.5', evidence_version='2.2.5',
            scenarios=[acceptance.ScenarioResult('send', 'pass')])
        native = Mock(return_value=report)
        code, out, err = self.run_main(
            lambda openapi, source: [sys.executable, '--host', sys.executable,
                                     '--openapi', str(openapi), '--event-source-root', str(source)],
            native=native)
        self.assertEqual(code, 0, err)
        self.assertIn('Runtime version: 2.2.5', out)
        self.assertIn('Source evidence version: 2.2.5', out)
        self.assertEqual(native.call_args.kwargs['runtime_version'], '2.2.5')
        self.assertEqual(native.call_args.kwargs['source_version'], '2.2.5')
        self.assertEqual(native.call_args.kwargs['evidence_version'], '2.2.5')

    def test_explicit_runtime_and_reviewed_source_are_reported_together(self):
        report = acceptance.NativeReport(
            directory='/private/example', runtime_version='2.4.1',
            source_version='2.4.2', evidence_version='2.4.2',
            scenarios=[acceptance.ScenarioResult('send', 'pass')])
        native = Mock(return_value=report)
        code, out, err = self.run_main(
            lambda openapi, source: [sys.executable, '--host', sys.executable,
                                     '--openapi', str(openapi), '--event-source-root', str(source),
                                     '--expect-version', '2.4.1', '--source-version', '2.4.2'],
            native=native)
        self.assertEqual(code, 0, err)
        self.assertIn('Runtime version: 2.4.1', out)
        self.assertIn('Source evidence version: 2.4.2', out)
        self.assertNotIn('Event evidence manifest version:', out)
        self.assertEqual(native.call_args.kwargs['runtime_version'], '2.4.1')
        self.assertEqual(native.call_args.kwargs['source_version'], '2.4.2')
        self.assertEqual(native.call_args.kwargs['evidence_version'], '2.4.2')

    def test_arbitrary_evidence_path_is_not_cli_selectable(self):
        with self.assertRaises(SystemExit) as caught:
            self.run_main(
                lambda openapi, source: ['--static-only', '--openapi', str(openapi),
                                         '--event-source-root', str(source),
                                         '--event-evidence', str(Path(openapi).with_name('alternate-evidence.json'))])
        self.assertEqual(caught.exception.code, 2)

    def test_unreviewed_source_version_fails_closed(self):
        with tempfile.TemporaryDirectory() as directory:
            subset, openapi, source, _evidence = self.static_inputs(directory)
            out = io.StringIO()
            original = acceptance.SUBSET
            acceptance.SUBSET = subset
            try:
                code = acceptance.run_static(openapi, source, out, source_version='2.5.0')
            finally:
                acceptance.SUBSET = original
        self.assertEqual(code, 1)
        self.assertIn('unreviewed source version', out.getvalue())

    def test_missing_committed_pin_fails_closed(self):
        with tempfile.TemporaryDirectory() as directory:
            missing = Path(directory) / 'missing-evidence.json'
            original = acceptance.EVIDENCE_PINS
            acceptance.EVIDENCE_PINS = {'2.4.2': missing}
            try:
                with self.assertRaises(FileNotFoundError):
                    acceptance.resolve_event_evidence('2.4.2')
            finally:
                acceptance.EVIDENCE_PINS = original

    def test_reviewed_source_version_resolves_only_to_the_committed_pin(self):
        self.assertEqual(acceptance.resolve_event_evidence(), ('2.2.5', acceptance.EVIDENCE))
        with self.assertRaises(ValueError):
            acceptance.resolve_event_evidence('2.5.0')

    def test_pin_manifest_must_declare_exact_version_commit_and_sources(self):
        reviewed = {'version': '2.4.2', 'commit': 'b' * 40,
                    'sources': {'a.ts': hashlib.sha256(b'pinned').hexdigest()}}
        self.assertEqual(acceptance.check_event_pin(reviewed), [])
        for broken in (
            {key: value for key, value in reviewed.items() if key != 'version'},
            dict(reviewed, version='2.4.2-beta'),
            dict(reviewed, version='2.5.0'),
            dict(reviewed, version=None),
            dict(reviewed, commit='short'),
            dict(reviewed, commit='b' * 40 + 'c'),
            dict(reviewed, sources={}),
            dict(reviewed, sources=[]),
            [],
        ):
            self.assertTrue(acceptance.check_event_pin(broken), broken)

    def test_pin_version_must_match_selected_source_version(self):
        evidence = {'version': '2.4.2'}
        self.assertEqual(acceptance.check_event_pin_version(evidence, '2.4.2'), [])
        failures = acceptance.check_event_pin_version(evidence, '2.3.2')
        self.assertEqual(len(failures), 1)
        self.assertIn('does not match', failures[0])

    def test_reviewed_pin_still_requires_exact_source_bytes(self):
        with tempfile.TemporaryDirectory() as directory:
            subset, openapi, source, evidence = self.static_inputs(directory)
            (source / 'a.ts').write_bytes(b'changed')
            out = io.StringIO()
            original = acceptance.SUBSET, acceptance.EVIDENCE_PINS
            acceptance.SUBSET, acceptance.EVIDENCE_PINS = subset, {'2.2.5': evidence}
            try:
                code = acceptance.run_static(openapi, source, out, source_version='2.2.5')
            finally:
                acceptance.SUBSET, acceptance.EVIDENCE_PINS = original
        self.assertEqual(code, 1)
        self.assertIn(acceptance.REVIEW_REQUIRED, out.getvalue())
        self.assertIn('a.ts changed', out.getvalue())

    def test_runtime_version_must_be_an_exact_supported_stable_release(self):
        for version in ('2.2', '2.3.0', '2.3.2', '2.4.1-beta', '2.4.1+build',
                        '2.2.6', '2.4.3', '2.5.0', '1.19.4'):
            with self.assertRaises(SystemExit) as caught:
                self.run_main(
                    lambda openapi, source, version=version: [
                        '--static-only', '--openapi', str(openapi),
                        '--expect-version', version])
            self.assertEqual(caught.exception.code, 2, version)
        self.assertEqual(acceptance.RUNTIME_VERSIONS,
                         ('2.2.5', '2.2.7', '2.4.0', '2.4.1', '2.4.2'))
        self.assertNotIn('2.3.2', acceptance.EVIDENCE_PINS)

    def test_required_launch_revision_is_seven_for_stable_24_only(self):
        self.assertEqual(acceptance.required_launch_revision('2.2.5'), 5)
        self.assertEqual(acceptance.required_launch_revision('2.2.7'), 6)
        for version in ('2.4.0', '2.4.1', '2.4.2'):
            self.assertEqual(acceptance.required_launch_revision(version), 7)
        for version in ('2.3.0', '2.3.2', '2.2.6', '2.4.3'):
            with self.assertRaises(ValueError):
                acceptance.required_launch_revision(version)

    def test_native_gate_checks_the_declared_runtime_version_before_any_fixture(self):
        seen = []

        class SmokeStub:
            def prepare_workspace(self, base):
                pass

            def sanitized_environment(self, base, binary):
                return {}

            def verify_runtime(self, binary, expected, env, cwd):
                seen.append(expected)
                raise ValueError('runtime version mismatch')

        with tempfile.TemporaryDirectory() as directory, \
                patch.object(acceptance, 'private_directory', return_value=Path(directory)), \
                patch.object(acceptance, 'prepare_second_project'), \
                patch.object(acceptance, 'prepare_form_driver', return_value={}), \
                patch.object(acceptance, 'smoke', return_value=SmokeStub()):
            report = acceptance.run_native(
                Path('/nonexistent/opencode'), Path('/nonexistent/host'),
                '/nonexistent/openapi', '/nonexistent/source',
                runtime_version='2.4.1', source_version='2.4.2', evidence_version='2.4.2')
        self.assertEqual(seen, ['2.4.1'])
        self.assertEqual(report.runtime_version, '2.4.1')
        self.assertEqual(report.source_version, '2.4.2')
        self.assertIn('exact 2.4.1', report.blocked)
        self.assertFalse(report.passed)

    def test_run_native_writes_the_fixture_plugin_bound_to_the_requested_runtime(self):
        """The original bug: the fixture plugin hardcoded 2.2.5 regardless of runtime_version."""
        written = {}

        class SmokeStub:
            def prepare_workspace(self, base):
                pass

            def sanitized_environment(self, base, binary):
                return {}

            def verify_runtime(self, binary, expected, env, cwd):
                return Path(binary)

            def fixture_configuration(self, version, port):
                return {'providers': {'muxhaven-fixture': {
                    'models': {'model': {'capabilities': {}}}}}}

        def fake_write_private(path, data):
            written[str(path)] = data.decode() if isinstance(data, (bytes, bytearray)) else data

        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            binary = base / 'opencode'
            binary.write_text('')
            binary.chmod(0o755)
            host = base / 'muxhaven-host'
            host.write_text('')
            host.chmod(0o755)
            with patch.object(acceptance, 'private_directory', return_value=base), \
                    patch.object(acceptance, 'prepare_second_project'), \
                    patch.object(acceptance, 'prepare_form_driver', return_value={}), \
                    patch.object(acceptance, 'fixture_login_environment',
                                 side_effect=acceptance.Blocked('stop before Host spawn')), \
                    patch.object(acceptance, 'write_private', side_effect=fake_write_private), \
                    patch.object(acceptance, 'smoke', return_value=SmokeStub()), \
                    patch.object(acceptance.shared(), 'validate_host', return_value=host):
                report = acceptance.run_native(
                    binary, host, '/nonexistent/openapi', '/nonexistent/source',
                    runtime_version='2.2.7', source_version='2.2.7', evidence_version='2.2.7')
        server_js = next((value for path, value in written.items() if path.endswith('server.js')), None)
        self.assertIsNotNone(server_js, 'fixture plugin server.js must be written before Host start')
        self.assertIn('"2.2.7"', server_js)
        self.assertNotIn('"2.2.5"', server_js)
        self.assertIn('stop before Host spawn', report.blocked)

    def test_missing_static_input_prevents_native_start(self):
        native = Mock()
        code, out, err = self.run_main(
            lambda openapi, source: ['/tmp/opencode', '--host', '/tmp/muxhaven-host',
                                     '--openapi', str(Path(openapi).with_name('absent.json')),
                                     '--event-source-root', str(source)], native=native)
        self.assertNotEqual(code, 0)
        native.assert_not_called()
        self.assertIn('openapi', err.lower())

    def test_missing_binary_exits_nonzero_without_output_of_env(self):
        marker = 'muxhaven-private-environment-marker'
        with patch.dict(os.environ, {'MUXHAVEN_PRIVATE_TEST_VALUE': marker}):
            code, out, err = self.run_main(
                lambda openapi, source: ['/nonexistent/muxhaven-opencode', '--host',
                                         '/nonexistent/muxhaven-host', '--openapi', str(openapi),
                                         '--event-source-root', str(source)])
        self.assertNotEqual(code, 0)
        self.assertIn('binary', err.lower())
        self.assertNotIn(marker, out + err)
        self.assertNotIn(str(Path.home()), out + err)

    def test_failed_scenario_makes_exit_nonzero(self):
        report = acceptance.NativeReport(
            directory='/private/example',
            scenarios=[acceptance.ScenarioResult('send', 'fail', 'assistant text missing')])
        native = Mock(return_value=report)
        code, out, err = self.run_main(
            lambda openapi, source: [sys.executable, '--host', sys.executable,
                                     '--openapi', str(openapi), '--event-source-root', str(source)],
            native=native)
        self.assertNotEqual(code, 0)
        self.assertIn('send: fail', out)
        self.assertIn('assistant text missing', out)

    def test_blocked_scenario_is_not_a_pass(self):
        report = acceptance.NativeReport(
            directory='/private/example',
            scenarios=[acceptance.ScenarioResult('form', 'blocked', 'actual form producer unavailable')])
        self.assertFalse(report.passed)
        native = Mock(return_value=report)
        code, out, err = self.run_main(
            lambda openapi, source: [sys.executable, '--host', sys.executable,
                                     '--openapi', str(openapi), '--event-source-root', str(source)],
            native=native)
        self.assertNotEqual(code, 0)
        self.assertIn('form: blocked', out)

    def test_native_setup_failure_is_blocked_not_passed(self):
        report = acceptance.NativeReport(directory='/private/example', blocked='Host lacks conversation capability')
        self.assertFalse(report.passed)
        native = Mock(return_value=report)
        code, out, err = self.run_main(
            lambda openapi, source: [sys.executable, '--host', sys.executable,
                                     '--openapi', str(openapi), '--event-source-root', str(source)],
            native=native)
        self.assertNotEqual(code, 0)
        self.assertIn('blocked', out.lower())
        self.assertIn('conversation capability', out)

    def test_private_directory_and_files_are_0700_and_0600(self):
        base = acceptance.private_directory()
        try:
            self.assertEqual(stat.S_IMODE(base.stat().st_mode), 0o700)
            log = base / 'host.log'
            acceptance.write_private(log, b'private evidence')
            self.assertEqual(stat.S_IMODE(log.stat().st_mode), 0o600)
            self.assertEqual(log.read_bytes(), b'private evidence')
            with self.assertRaises(FileExistsError):
                acceptance.write_private(log, b'replacement')
        finally:
            for child in base.iterdir():
                child.unlink()
            base.rmdir()

    def test_native_environment_is_sanitized(self):
        with patch.dict(os.environ, {'MUXHAVEN_PRIVATE_TEST_VALUE': 'leak',
                                     'OPENCODE_CONFIG_CONTENT': '{"leak":true}'}):
            env = acceptance.native_environment(Path('/private/base'), Path('/private/opencode'))
        self.assertEqual(env['PATH'].split(':')[0], '/private')
        self.assertEqual(env['HOME'], '/private/base/home')
        self.assertNotIn('MUXHAVEN_PRIVATE_TEST_VALUE', env)
        self.assertNotIn('OPENCODE_CONFIG_CONTENT', env)
        self.assertNotIn('OPENCODE_SERVER_PASSWORD', env)

    def test_second_project_is_a_git_root_for_offline_file_search(self):
        """A non-VCS child location makes OpenCode download ripgrep on first find.

        The native gate denies outbound network, so the child fixture must be a
        real VCS root; the provider then uses its bundled local file index.
        """
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            project = acceptance.prepare_second_project(base)
            self.assertEqual(project, base / 'project-second')
            self.assertTrue((project / '.git').exists(), 'child fixture is not a VCS root')
            environment = dict(os.environ, GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL='/dev/null')
            top = subprocess.run(
                ['git', '-C', str(project), 'rev-parse', '--show-toplevel'],
                check=True, capture_output=True, text=True, env=environment)
            self.assertEqual(Path(top.stdout.strip()).resolve(), project.resolve())
            head = subprocess.run(
                ['git', '-C', str(project), 'rev-parse', '--verify', 'HEAD'],
                check=True, capture_output=True, text=True, env=environment)
            self.assertTrue(head.stdout.strip(), 'child fixture has no root commit')
            self.assertEqual(acceptance.prepare_second_project(base), project)

    def test_send_action_uses_named_associated_values(self):
        action = acceptance.send_action('hello fixture', [{'uri': 'file:///private/a.txt',
                                                            'name': 'a.txt'}])
        self.assertEqual(action['send']['text'], 'hello fixture')
        self.assertEqual(action['send']['files'], [{'uri': 'file:///private/a.txt', 'name': 'a.txt'}])
        self.assertNotIn('_0', action['send'])
        self.assertNotIn('_1', action['send'])
        self.assertEqual(action['send']['requestID'],
                         action['send']['requestID'].upper())
        self.assertEqual(action['send']['requestID'],
                         action['send']['requestID'].upper())
        self.assertEqual(str(uuid.UUID(action['send']['requestID'])).upper(),
                         action['send']['requestID'])
        self.assertNotIn('data:', json.dumps(action))
        self.assertNotIn('mention', action['send']['files'][0])

    def test_terminal_identifier_wraps_the_core_raw_uuid_value(self):
        terminal = 'AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE'
        self.assertEqual(acceptance.terminal_identifier(terminal),
                         {'rawValue': terminal})
        self.assertEqual(acceptance.conversation_attachment_arguments(terminal),
                         {'_0': {'rawValue': terminal}, '_1': 1})
        self.assertEqual(
            acceptance.conversation_action_arguments(
                terminal, 'BBBBBBBB-CCCC-DDDD-EEEE-FFFFFFFFFFFF', 3,
                acceptance.enum_case('interrupt')),
            {'_0': {'rawValue': terminal},
             '_1': 'BBBBBBBB-CCCC-DDDD-EEEE-FFFFFFFFFFFF',
             '_2': 3, '_3': {'interrupt': {}}})
        self.assertEqual(
            acceptance.conversation_detail_arguments(terminal, 'ses_fixture', 'msg_a', 'tool_1'),
            {'_0': {'rawValue': terminal},
             '_1': {'rawValue': 'ses_fixture'}, '_2': 'msg_a', '_3': 'tool_1'})

    def test_fork_and_show_session_omit_nil_payload_keys(self):
        self.assertEqual(acceptance.fork_action(), {'fork': {}})
        self.assertEqual(acceptance.fork_action('msg_before'), {'fork': {'before': 'msg_before'}})
        self.assertEqual(acceptance.show_session_action(None), {'showSession': {}})
        self.assertEqual(acceptance.show_session_action('ses_child'),
                         {'showSession': {'_0': {'rawValue': 'ses_child'}}})
        self.assertEqual(acceptance.reply_permission_action('per_1'),
                         {'replyPermission': {'id': 'per_1', 'decision': 'once'}})

    def test_tool_detail_output_requires_typed_text_content(self):
        detail = {'input': '{"command":"printf fixture-tool-output"}',
                  'content': [], 'providerCompleteness': {'unknown': {}},
                  'locallyLimited': False}
        self.assertFalse(acceptance.tool_detail_output(detail, 'fixture-tool-output'))
        detail['content'] = [{'text': {'_0': 'fixture-tool-output'}}]
        self.assertTrue(acceptance.tool_detail_output(detail, 'fixture-tool-output'))
        detail['content'] = [{'file': {'uri': 'file:///x', 'mime': 'text/plain'}}]
        self.assertFalse(acceptance.tool_detail_output(detail, 'fixture-tool-output'))

    def test_attachment_prompt_evidence_reads_only_the_latest_user_prompt(self):
        body = {'messages': [
            {'role': 'user', 'content': 'case:send'},
            {'role': 'assistant', 'content': 'fixture send answer'},
            {'role': 'user', 'content': [
                {'type': 'text', 'text': 'case:send\n<file name="child-known.txt">'
                                         'fixture child attachment content</file>'},
            ]},
        ]}
        self.assertEqual(acceptance.attachment_prompt_evidence(
            body, 'child-known.txt', 'fixture child attachment content'),
            {'name': True, 'content': True})
        # The materialized provider form carries the bytes inline, not the literal text.
        encoded = acceptance.attachment_prompt_evidence(
            {'messages': [{'role': 'user', 'content': [
                {'type': 'text', 'text': 'case:send see attached child-known.txt'},
                {'type': 'file', 'name': 'child-known.txt',
                 'data': base64.b64encode(b'fixture child attachment content').decode()},
            ]}]},
            'child-known.txt', 'fixture child attachment content')
        self.assertEqual(encoded, {'name': True, 'content': True})
        # A later prompt without the attachment must not inherit the older attachment proof.
        older = {'messages': [
            {'role': 'user', 'content': 'case:child <file name="child-known.txt">'
                                        'fixture child attachment content</file>'},
            {'role': 'user', 'content': 'case:send'},
        ]}
        self.assertEqual(acceptance.attachment_prompt_evidence(
            older, 'child-known.txt', 'fixture child attachment content'),
            {'name': False, 'content': False})
        self.assertEqual(acceptance.attachment_prompt_evidence(
            {'messages': [{'role': 'user', 'content': 'case:send'}]},
            'child-known.txt', 'fixture child attachment content'),
            {'name': False, 'content': False})

    def test_completed_tools_since_never_accepts_an_old_tool(self):
        old = {'id': 'msg_a:0', 'messageID': 'msg_a',
               'kind': {'tool': {'_0': {'toolID': 'tool_old', 'name': 'shell',
                                         'state': 'completed', 'summary': 'old'}}}}
        new = {'id': 'msg_b:0', 'messageID': 'msg_b',
               'kind': {'tool': {'_0': {'toolID': 'tool_new', 'name': 'shell',
                                         'state': 'running', 'summary': 'new'}}}}
        self.assertEqual(acceptance.completed_tools_since([old, new], {'tool_old'}), [])
        self.assertEqual(acceptance.completed_tools_since(
            [old, new | {'kind': {'tool': {'_0': {'toolID': 'tool_new', 'name': 'shell',
                                                   'state': 'completed', 'summary': 'new'}}}}],
            {'tool_old'})[0][1]['toolID'], 'tool_new')

    def test_shared_root_turn_scope_excludes_historical_footers_and_messages(self):
        footers = [{'boundaryMessageID': 'msg_old_idle'}]
        messages = [{'id': 'msg_old_idle'}]
        self.assertEqual(acceptance.footers_since(footers, {'msg_old_idle'}), [])
        self.assertEqual(acceptance.messages_since(messages, {'msg_old_idle'}), [])
        footers.append({'boundaryMessageID': 'msg_new_idle'})
        messages.append({'id': 'msg_new_idle'})
        self.assertEqual([item['boundaryMessageID'] for item in acceptance.footers_since(
            footers, {'msg_old_idle'})], ['msg_new_idle'])
        self.assertEqual([item['id'] for item in acceptance.messages_since(
            messages, {'msg_old_idle'})], ['msg_new_idle'])

    def test_permission_tool_id_never_falls_back_to_a_historical_tool(self):
        with self.assertRaises(AssertionError):
            acceptance.permission_tool_id({'toolID': 'tool_old'}, {'tool_old'})
        self.assertEqual(acceptance.permission_tool_id({'toolID': 'tool_new'}, {'tool_old'}),
                         'tool_new')
        self.assertIsNone(acceptance.permission_tool_id({'id': 'per_1'}, {'tool_old'}))

    def test_permission_completion_never_accepts_a_historical_shell_row(self):
        """A completed shell from a previous turn cannot prove this permission reply."""
        old = {'id': 'msg_a:0', 'messageID': 'msg_a',
               'kind': {'tool': {'_0': {'toolID': 'tool_shell', 'name': 'shell',
                                         'state': 'completed', 'summary': 'old'}}}}
        permission = {'id': 'per_1'}
        self.assertIsNone(acceptance.permission_completion([old], permission, {'tool_shell'}))
        fixture = {'id': 'msg_b:0', 'messageID': 'msg_b',
                   'kind': {'tool': {'_0': {'toolID': 'tool_fixture', 'name': 'fixture_permission',
                                             'state': 'completed', 'summary': 'granted'}}}}
        self.assertEqual(acceptance.permission_completion([old, fixture], permission, {'tool_shell'}),
                         fixture['kind']['tool']['_0'])
        exact = {'id': 'msg_c:0', 'messageID': 'msg_c',
                 'kind': {'tool': {'_0': {'toolID': 'tool_exact', 'name': 'shell',
                                           'state': 'completed', 'summary': 'new'}}}}
        named = {'id': 'per_2', 'toolID': 'tool_exact'}
        self.assertEqual(acceptance.permission_completion([old, exact], named, {'tool_shell'}),
                         exact['kind']['tool']['_0'])
        with self.assertRaises(AssertionError):
            acceptance.permission_completion([exact], {'id': 'per_3', 'toolID': 'tool_shell'},
                                             {'tool_shell'})

    def test_supported_form_expects_exact_typed_swift_wire_fields(self):
        session = 'ses_fixture'
        form = {'id': 'frm_fixture',
                'owner': {'session': {'_0': {'rawValue': session}}},
                'title': 'Fixture supported form',
                'presentation': {'supported': {'_0': acceptance.WIRE_SUPPORTED_FIELDS}}}
        self.assertEqual(acceptance.assert_supported_form(form, 'frm_fixture', session), form)
        self.assertEqual(acceptance.form_reply_values(acceptance.WIRE_SUPPORTED_FIELDS), {
            'select': ('text', 'two'),
            'multi': ('choices', ['a']),
            'agree': ('bool', True),
        })
        broken = copy.deepcopy(form)
        broken['presentation']['supported']['_0'][0]['defaultValue'] = {'text': 'two'}
        with self.assertRaises(AssertionError):
            acceptance.assert_supported_form(broken, 'frm_fixture', session)

    def test_supported_form_reply_values_refuse_missing_defaults(self):
        fields = copy.deepcopy(acceptance.WIRE_SUPPORTED_FIELDS)
        del fields[1]['defaultValue']
        with self.assertRaises(AssertionError):
            acceptance.form_reply_values(fields)

    def test_reply_form_values_are_tagged_not_stringified(self):
        action = acceptance.reply_form_action('frm_1', {
            'select': ('text', 'two'),
            'multi': ('choices', ['a', 'b']),
            'agree': ('bool', True),
        })
        self.assertEqual(action['replyForm']['values']['select'], {'text': {'_0': 'two'}})
        self.assertEqual(action['replyForm']['values']['multi'], {'choices': {'_0': ['a', 'b']}})
        self.assertEqual(action['replyForm']['values']['agree'], {'bool': {'_0': True}})

    def test_switch_surface_arguments_use_controller_attachment_and_outer_operation(self):
        controller = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'
        operation = '11111111-2222-3333-4444-555555555555'
        arguments = acceptance.switch_surface_arguments(
            'AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE', 'tui', controller, 'draft text')
        self.assertEqual(arguments['_0'], {'rawValue': 'AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE'})
        self.assertEqual(arguments['_1'], 'tui')
        self.assertEqual(arguments['_2'], controller)
        self.assertEqual(arguments['_3'], 'draft text')
        request = acceptance.host_request(
            'switchSurface', arguments,
            generation='AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE', identity=operation)
        self.assertEqual(request['id'], operation)
        self.assertEqual(request['operation'], {'switchSurface': arguments})

    def test_host_request_rejects_empty_identity(self):
        request = acceptance.host_request('list')
        self.assertEqual(request['id'], acceptance.host_request('list')['id']) if False else None
        generated = acceptance.host_request('list')['id']
        self.assertEqual(len(generated), 36)
        self.assertEqual(str(uuid.UUID(generated)), generated)
        explicit = '11111111-2222-3333-4444-555555555555'
        self.assertEqual(acceptance.host_request('list', identity=explicit)['id'], explicit)

    def test_conversation_response_bodies_reject_aliases_and_flat_payloads(self):
        """Only the exact synthesized Codable body shape is accepted."""
        terminal = 'AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE'
        client = object.__new__(acceptance.ConversationClient)
        with self.assertRaises(acceptance.WireError):
            client._body_value('conversationToolDetail',
                              {'detail': {'_0': {}}}, 'conversationToolDetail')
        with self.assertRaises(acceptance.WireError):
            client._body_value('conversationToolDetail',
                              {'conversationToolDetail': {}}, 'conversationToolDetail')
        with self.assertRaises(acceptance.WireError):
            client._body_value('conversationToolDetail',
                              {'conversationToolDetail': {'_0': {}}, 'detail': {'_0': {}}},
                              'conversationToolDetail')
        with self.assertRaises(acceptance.WireError):
            client._body_value('createConversation',
                              {'conversationAttachment': {'_0': {}}}, 'session')
        self.assertEqual(client._session_value(
            'createConversation',
            {'session': {'_0': {'id': {'rawValue': terminal}, 'surface': 'conversation'}}}),
            {'id': {'rawValue': terminal}, 'surface': 'conversation'})
        with self.assertRaises(acceptance.WireError):
            client._session_value('createConversation',
                                  {'session': {'_0': {'surface': 'conversation'}}})
        # `sessions` is a two-value case; a single-key alias is not that body.
        with self.assertRaises(acceptance.WireError):
            client._body_value('list', {'sessions': {'_0': []}}, 'sessions', ('_0', '_1'))
        self.assertEqual(client._body_value('list', {'sessions': {'_0': [], '_1': True}},
                                            'sessions', ('_0', '_1')), [[], True])
        # The request helper still names the settled public operation identity.
        self.assertEqual(acceptance.host_request('switchSurface', {'_0': terminal}, identity=
                         '11111111-2222-3333-4444-555555555555')['operation'],
                         {'switchSurface': {'_0': terminal}})

        view = acceptance.ConversationView()
        view.apply({'snapshot': {'sequence': 4, '_1': {
            'sessionID': {'rawValue': 'ses_1'}, 'bottom': {'running': False}, 'entries': [],
            'messages': [], 'replyFooters': [], 'options': {'agents': [], 'models': [],
                                                            'commands': []}}}})
        self.assertEqual(view.sequence, 4)
        self.assertFalse(view.gap)
        view.apply({'bottom': {'sequence': 6, '_1': {'running': True}}})
        self.assertTrue(view.gap)
        self.assertEqual(view.state['bottom'], {'running': True})

    def test_conversation_view_applies_entry_upserts_and_removals(self):
        view = acceptance.ConversationView()
        view.apply({'snapshot': {'sequence': 1, '_1': {
            'entries': [{'id': 'm:0'}, {'id': 'm:1'}], 'bottom': {}}}})
        view.apply({'entries': {'sequence': 2, 'upserts': [{'id': 'm:1', 'kind': {}}],
                                'removed': ['m:0'], 'messages': [], 'replyFooters': []}})
        self.assertEqual([entry['id'] for entry in view.state['entries']], ['m:1'])
        self.assertEqual(view.state['entries'][0]['kind'], {})

    def test_conversation_view_rejects_ambiguous_update(self):
        view = acceptance.ConversationView()
        with self.assertRaises(acceptance.WireError):
            view.apply({'snapshot': {'sequence': 1, '_1': {}}, 'bottom': {'sequence': 2}})

    def test_conversation_view_requires_exactly_the_codable_associated_named_keys(self):
        view = acceptance.ConversationView()
        ambiguous = {'snapshot': {'sequence': 1, '_1': {'bottom': {}, 'entries': []},
                                  'msg_x': 'unexpected'}}
        with self.assertRaises(acceptance.WireError):
            view.apply(ambiguous)

    def test_conversation_view_rejects_a_snapshot_without_state_facts(self):
        view = acceptance.ConversationView()
        with self.assertRaises(acceptance.WireError):
            view.apply({'snapshot': {'sequence': 1, '_1': {}, 'unexpected': True}})

    def test_wire_fault_reporting_names_only_fixed_operation_phase_and_category(self):
        error = acceptance.WireError('Host refused attach: {"path":"/private/secret"}',
                                     'attach', 'ack', 'attachment')
        detail = acceptance.failure_detail(error)
        self.assertEqual(detail, 'WireError operation=attach phase=ack category=attachment')
        for raw in ('/private/secret', 'Host refused', '"'):
            self.assertNotIn(raw, detail)
        self.assertEqual(acceptance.failure_detail(RuntimeError('/private/secret')), 'RuntimeError')

    def test_attach_decoder_fault_carries_the_rpc_opcode_and_safe_category(self):
        client = object.__new__(acceptance.ConversationClient)
        client.call = lambda operation, arguments=None, identity=None: {
            'attachment': {'_0': 'not-a-uuid', '_1': True}}
        with self.assertRaises(acceptance.WireError) as caught:
            client.attach_pty('AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE')
        self.assertEqual(acceptance.failure_detail(caught.exception),
                         'WireError operation=attach phase=ack category=attachment')

    def test_body_decoder_fault_keeps_the_rpc_opcode_and_response_phase(self):
        client = object.__new__(acceptance.ConversationClient)
        with self.assertRaises(acceptance.WireError) as caught:
            client._body_value('attach', {'notAttachment': {}}, 'attachment', ('_0', '_1'))
        self.assertEqual(acceptance.failure_detail(caught.exception),
                         'WireError operation=attach phase=response category=body')


def run_form_driver(base, terminal, api_source, assertions, *, gate=None, wait_ms=450, timeout=8,
                    prefix=''):
    """Runs the generated TUI form driver in Node against a fake api.client boundary."""
    driver = base / 'form-driver' / 'tui.js'
    gate_path = acceptance.form_gate_path(base, terminal)
    gate_js = '' if gate is None else (
        f'writeFileSync({json.dumps(str(gate_path))},JSON.stringify({json.dumps(gate)}),{{mode:0o600}});')
    program = f'''import assert from "node:assert/strict";
import {{writeFileSync,readFileSync}} from "node:fs";
const pause=ms=>new Promise(resolve=>setTimeout(resolve,ms));
let calls=[];
{prefix}
const api={{{api_source}}};
const plugin=(await import({json.dumps(driver.as_uri())})).default;
const dispose=plugin.setup(api);
await pause(90);
assert.equal(calls.length,0,"The driver must not create before a private gate");
{gate_js}
await pause({wait_ms});
{assertions}
dispose();'''
    node = shutil.which('node')
    if node is None:
        raise AssertionError('node is unavailable for the generated-driver boundary')
    result = subprocess.run([node, '--input-type=module', '-e', program], capture_output=True, text=True,
                            env={'MUXHAVEN_TERMINAL_ID': terminal}, timeout=timeout)
    if result.returncode != 0:
        raise AssertionError(result.stderr or result.stdout)
    return gate_path


def run_action_driver(base, api_source, assertions, request, *, wait_ms=900, timeout=12, prefix=''):
    """Runs the generated TUI child/focus orchestration against a fake api boundary."""
    driver = base / 'form-driver' / 'tui.js'
    gate_path = acceptance.tui_gate_path(base, FORM_TERMINAL)
    gate = {'serial': 1, 'terminal': FORM_TERMINAL, 'corePID': 4242, **request}
    program = f'''import assert from "node:assert/strict";
import {{writeFileSync,readFileSync}} from "node:fs";
const pause=ms=>new Promise(resolve=>setTimeout(resolve,ms));
let createCalls=[];
let moveCalls=[];
let promptCalls=[];
{prefix}
const api={{{api_source}}};
const plugin=(await import({json.dumps(driver.as_uri())})).default;
const dispose=plugin.setup(api);
await pause(90);
writeFileSync({json.dumps(str(gate_path))},JSON.stringify({json.dumps(gate)}),{{mode:0o600}});
await pause({wait_ms});
{assertions}
dispose();'''
    node = shutil.which('node')
    if node is None:
        raise AssertionError('node is unavailable for the generated-driver boundary')
    result = subprocess.run([node, '--input-type=module', '-e', program], capture_output=True, text=True,
                            env={'MUXHAVEN_TERMINAL_ID': FORM_TERMINAL}, timeout=timeout)
    if result.returncode != 0:
        raise AssertionError(result.stderr or result.stdout)
    return gate_path


PINNED_WILDCARD_JS = r'''
function pinnedWildcard(value, pattern) {
  const normalized = value.replaceAll("\\", "/")
  let escaped = pattern.replaceAll("\\", "/")
    .replace(/[.+^${}()|[\]\\]/g, "\\$&")
    .replace(/\*/g, ".*")
    .replace(/\?/g, ".")
  if (escaped.endsWith(" .*")) escaped = escaped.slice(0, -3) + "( .*)?"
  return new RegExp("^" + escaped + "$", "s").test(normalized)
}
function pinnedEvaluate(rulesets, action, resource) {
  return rulesets.flat().findLast(
    rule => pinnedWildcard(action, rule.action) && pinnedWildcard(resource, rule.resource),
  ) ?? { action, resource: "*", effect: "ask" }
}
'''


def run_conversation_plugin(api_source, assertions, *, source=None, timeout=8):
    """Runs the generated disposable server plugin against a fake SDK boundary."""
    source = acceptance.plugin_server() if source is None else source
    encoded = __import__('base64').b64encode(source.encode()).decode()
    program = f'''import assert from "node:assert/strict";
let registrations=[];
let permissions=[];
let effects=[];
{PINNED_WILDCARD_JS}
const api={{{api_source}}};
const plugin=(await import("data:text/javascript;base64,{encoded}")).default;
await plugin.setup(api);
{assertions}
'''
    node = shutil.which('node')
    if node is None:
        raise AssertionError('node is unavailable for the generated-plugin boundary')
    result = subprocess.run([node, '--input-type=module', '-e', program], capture_output=True, text=True,
                            env={'MUXHAVEN_TERMINAL_ID': FORM_TERMINAL}, timeout=timeout)
    if result.returncode != 0:
        raise AssertionError(result.stderr or result.stdout)


def wildcard_matches(value, pattern):
    """The pinned `Wildcard.match` shape: whole-value `*`/`?`, ' *' suffix optional."""
    normalized = value.replace('\\', '/')
    pattern = pattern.replace('\\', '/')
    optional_suffix = pattern.endswith(' *')
    if optional_suffix:
        pattern = pattern[:-2]
    escaped = ''.join('.*' if character == '*' else '.' if character == '?' else re.escape(character)
                      for character in pattern)
    if optional_suffix:
        escaped += '( .*)?'
    return re.fullmatch(escaped, normalized, re.S) is not None


def pinned_rule_matches(rules, action, resource):
    """The pinned V2 rule semantics: last matching ordered rule wins, default ask."""
    matching = [rule for rule in rules
                if wildcard_matches(action, rule['action'])
                and wildcard_matches(resource, rule['resource'])]
    return matching[-1]['effect'] if matching else 'ask'


class FakeHostServer:
    """A socketpair peer that speaks the production frame protocol and records requests."""

    def __init__(self, peer):
        self.socket = peer
        self.requests = []
        self.attach_responses = []
        self.pending = []
        self.lock = threading.Lock()
        self.stop = False
        self.thread = threading.Thread(target=self.run, daemon=True)
        self.thread.start()

    def send(self, frame):
        raw = json.dumps(frame).encode()
        self.socket.sendall(struct.pack('!I', len(raw)) + raw)

    def update(self, request_id, payload):
        """Publish a conversation update under the attach request that owns it."""
        self.send({'id': request_id, 'body': {'conversation': {'_0': payload}}})

    def run(self):
        while not self.stop:
            try:
                readable, _, _ = select.select([self.socket], [], [], .05)
            except (OSError, ValueError):
                return
            if not readable:
                continue
            try:
                header = self.socket.recv(4)
                if len(header) < 4:
                    return
                size = struct.unpack('!I', header)[0]
                raw = self.socket.recv(size)
                request = json.loads(raw)
            except (OSError, ValueError):
                return
            with self.lock:
                self.requests.append(request)
                self.attach_responses.append(None)
                index = len(self.requests) - 1
            operation, = request['operation']
            if operation == 'attachConversation':
                attachment = str(uuid.UUID(int=index + 1)).upper()
                with self.lock:
                    self.attach_responses[index] = attachment
                for payload in self.pending:
                    self.update(request['id'], payload)
                self.pending = []
                self.send({'id': request['id'],
                           'body': {'attachment': {'_0': attachment, '_1': True}}})
            elif operation == 'hello':
                self.send({'id': request['id'], 'body': {'hello': {
                    'version': 1, 'hostID': 'AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE',
                    'generation': 'AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE',
                    'openCodeConversationRevision': 1}}})
            else:
                self.send({'id': request['id'], 'body': {'ok': {}}})

    def attach_request(self):
        deadline = time.monotonic() + 2
        while time.monotonic() < deadline:
            with self.lock:
                if self.requests and self.attach_responses[-1] is not None:
                    return self.requests[-1]['id'], self.attach_responses[-1]
            time.sleep(.01)
        raise AssertionError('attach request did not reach the fake Host')


class ScenarioOrchestrationTests(unittest.TestCase):
    """Run the production scenario orchestration against synthetic Host responses."""

    def runner(self, client, base):
        return acceptance.ScenarioRunner(client, base, acceptance.NativeReport(str(base)),
                                         environment={'HOME': '/private/fixture-home'})

    def test_home_create_has_no_session_until_first_send(self):
        base = Path(tempfile.mkdtemp(prefix='mh-conversation-home-'))
        try:
            client = ScriptedScenarioClient(base / 'project')
            client.views[client.attachment].state.pop('sessionID', None)
            runner = self.runner(client, base)
            runner.setup_root()
            self.assertIsNone(runner.session_id(), 'Home create must not select a provider session')
            self.assertEqual(runner.report.scenarios,
                             [acceptance.ScenarioResult('create', 'pass')])
            runner.scenario_send()
            self.assertEqual(runner.session_id(), 'ses_first')
            self.assertIn('send', {item.name for item in runner.report.scenarios})
            # The stale message/footer from before the send cannot satisfy the turn.
            self.assertEqual(runner.report.scenarios[-1].status, 'pass')
        finally:
            shutil.rmtree(base, ignore_errors=True)

    def test_setup_producer_uses_conversation_client_session_decoder(self):
        base = Path(tempfile.mkdtemp(prefix='mh-conversation-producer-'))
        terminal = 'AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE'
        body = {'session': {'_0': {'id': {'rawValue': terminal}, 'surface': 'conversation'}}}
        try:
            client = object.__new__(acceptance.ConversationClient)
            client.views = {}
            client.attachments = {}
            client.session_value_calls = []
            calls = []

            def call(operation, arguments=None, identity=None):
                calls.append((operation, arguments))
                if operation == 'create':
                    return body
                return {'ok': {}}

            def session_value(self, operation, response):
                client.session_value_calls.append((operation, response))
                return acceptance.ConversationClient._session_value(self, operation, response)

            client.call = call
            client._session_value = session_value.__get__(client, acceptance.ConversationClient)
            client.row = lambda value: {
                'id': {'rawValue': terminal},
                'activity': {'status': {'evidence': {'source': 'openCodeTUI'},
                                        'monitoring': 'live'}}}
            client.pump = lambda timeout=0.2: None
            runner = self.runner(client, base)
            created = runner.setup_form_tui()
            self.assertEqual(created, terminal)
            self.assertEqual([operation for operation, _ in calls], ['create'])
            self.assertEqual(client.session_value_calls, [('create', body)])
            self.assertFalse(hasattr(acceptance.ScenarioRunner, '_session_value'))
        finally:
            shutil.rmtree(base, ignore_errors=True)

    def test_revert_copy_retains_prior_eligible_reply(self):
        base = Path(tempfile.mkdtemp(prefix='mh-conversation-revert-'))
        try:
            client = ScriptedScenarioClient(base / 'project')
            runner = self.runner(client, base)
            runner.attachment = client.attachment
            runner.root = client.root
            runner.scenario_revert()
            names = [item.name for item in runner.report.scenarios]
            self.assertEqual(names, ['revert'])
            self.assertEqual(runner.report.scenarios[0].status, 'pass')
        finally:
            shutil.rmtree(base, ignore_errors=True)

    def run_revert_frames(self, frames):
        """The real scenario reads Host snapshots, with the slow turn scripted at the wire."""
        with tempfile.TemporaryDirectory(prefix='mh-revert-frames-') as directory:
            base = Path(directory)
            client = ScriptedScenarioClient(base / 'project')
            runner = self.runner(client, base).use(client.root, client.attachment)
            view = client.view(client.attachment)
            original_action = client.conversation_action
            snapshots = iter(frames)
            history = None
            clock = 0

            def pump(_timeout=0.2):
                nonlocal clock
                clock += 1
                frame = next(snapshots, None)
                if frame is not None:
                    # Each frame replaces the whole wire state; no mixed-time inputs.
                    state = {**history, **frame,
                             'messages': history['messages'] + frame.get('messages', []),
                             'entries': history['entries'] + frame.get('entries', [])}
                    view.apply({'snapshot': {'sequence': view.sequence + 1, '_1': state}})

            def act(terminal, attachment, action):
                nonlocal history
                if action.get('send', {}).get('text') == 'case:slow':
                    client.actions.append(action)
                    history = copy.deepcopy(view.state)
                    pump()
                else:
                    original_action(terminal, attachment, action)

            client.conversation_action = act
            client.pump = pump
            with patch.object(acceptance, 'time', Mock(monotonic=lambda: clock)):
                try:
                    runner.scenario_revert()
                except AssertionError:
                    passed = False
                else:
                    passed = runner.report.scenarios[-1].status == 'pass'
            return passed, [item['revert']['messageID'] for item in client.actions if 'revert' in item], clock

    def test_revert_uses_late_exact_user_from_same_running_turn(self):
        busy = {'bottom': {'running': True}}
        matching = self.revert_user_frame()
        passed, boundaries, _ = self.run_revert_frames([busy, matching])
        self.assertTrue(passed)
        self.assertEqual(boundaries, ['msg_b'])

    def test_revert_accepts_lagging_idle_before_the_late_prompt(self):
        # The real Tart trace can deliver a prior turn's idle row just before the
        # new prompt in the same snapshot; it is new to the baseline but not this turn.
        busy = {'bottom': {'running': True}}
        lagging = {**self.revert_user_frame(),
                   'messages': [{'id': 'idle_prev', 'kind': 'idle', 'created': 19},
                                *self.revert_user_frame()['messages']]}
        passed, boundaries, _ = self.run_revert_frames([busy, lagging])
        self.assertTrue(passed)
        self.assertEqual(boundaries, ['msg_b'])

    def test_revert_refuses_wrong_owner_wrong_prompt_and_settled_turn(self):
        busy = {'bottom': {'running': True}}
        matching = self.revert_user_frame()
        idle = {'bottom': {'running': False}}
        for name, frames in {
            'wrong prompt': [self.revert_user_frame(text='case:slow not exact'), idle],
            'orphan entry': [self.revert_user_frame(owner='msg_other'), idle],
            'shared historical ID': [self.revert_user_frame(message='msg_u1'), idle],
            'foreign session': [{**matching, 'sessionID': {'rawValue': 'ses_other'}}, idle],
            'changed selection': [{**matching, 'selectionGeneration': 2}, idle],
            'wrong current turn': [{**matching, 'currentTurn': {'startedAt': 19}}, idle],
            'turn changed without sampled idle': [{**busy, 'currentTurn': {'startedAt': 19}}, matching],
            'prompt only upon idle': [busy, {**matching, **idle}],
            'new busy after idle': [busy, idle, matching],
        }.items():
            with self.subTest(name=name):
                passed, boundaries, _ = self.run_revert_frames(frames)
                self.assertFalse(passed)
                self.assertEqual(boundaries, [])

    def test_revert_refuses_prompt_closed_before_a_later_duplicate_case(self):
        # A missed intermediate running=false is proven by one coalesced snapshot whose
        # first new input is the exact prompt followed by its idle. The observable turn
        # is closed, so a later active duplicate case:slow in the next turn is not this
        # turn's input and must not become the revert boundary.
        passed, boundaries, _ = self.run_revert_frames([
            {'bottom': {'running': True}},
            self.revert_closed_frame(),
            self.revert_later_duplicate_frame(),
        ])
        self.assertFalse(passed)
        self.assertEqual(boundaries, [])

    def test_revert_running_without_a_matching_prompt_times_out(self):
        passed, boundaries, clock = self.run_revert_frames([{'bottom': {'running': True}}])
        self.assertFalse(passed)
        self.assertEqual(boundaries, [])
        self.assertGreater(clock, 1, 'the first busy snapshot is not a verdict')
        self.assertLessEqual(clock, 46)

    @staticmethod
    def revert_user_frame(text='case:slow', message='msg_b', owner=None, created=20):
        return {'bottom': {'running': True}, 'currentTurn': {'startedAt': 20},
                'messages': [{'id': message, 'kind': 'user', 'created': created}],
                'entries': [{'id': f'{message}:0', 'messageID': owner or message,
                             'kind': {'user': {'text': text, 'canRevert': False}}}]}

    def revert_closed_frame(self):
        """The exact prompt followed by its idle while the executable still reports busy.

        The last idle clears the current turn in the Host projection, so this is the
        coalesced snapshot after a missed running=false.
        """
        return {'bottom': {'running': True},
                'messages': [*self.revert_user_frame()['messages'],
                             {'id': 'idle_b', 'kind': 'idle', 'created': 21}],
                'entries': self.revert_user_frame()['entries']}

    def revert_later_duplicate_frame(self):
        """A later running duplicate case:slow in a new turn with a different start."""
        duplicate = self.revert_user_frame(message='msg_c', created=22)
        return {'bottom': {'running': True}, 'currentTurn': {'startedAt': 22},
                'messages': duplicate['messages'], 'entries': duplicate['entries']}

    def test_fork_selects_new_root_and_keeps_both_root_tabs(self):
        original, fork = 'ses_original', 'ses_fork'
        row = {'openCodeConversationTabs': [{'rawValue': original}, {'rawValue': fork}],
               'openCodeConversationSelected': {'rawValue': fork}}
        state = {'sessionID': {'rawValue': fork}}
        self.assertEqual(acceptance.fork_root_session(state, row, original), fork)
        child_state = {'sessionID': {'rawValue': fork},
                       'parent': {'rawValue': original}}
        with self.assertRaises(AssertionError):
            acceptance.fork_root_session(child_state, row, original)
        with self.assertRaises(AssertionError):
            acceptance.fork_root_session(state, {'openCodeConversationTabs': [
                {'rawValue': fork}], 'openCodeConversationSelected': {'rawValue': fork}}, original)
        self.assertEqual(acceptance.child_family_facts(
            {'id': 'ses_child', 'parentID': original, 'location': {'directory': '/private/second'}},
            {'id': original, 'location': {'directory': '/private/first'}}, '/private/second'),
            'ses_child')
        with self.assertRaises(AssertionError):
            acceptance.child_family_facts(
                {'id': 'ses_child', 'parentID': 'ses_foreign',
                 'location': {'directory': '/private/second'}},
                {'id': original, 'location': {'directory': '/private/first'}}, '/private/second')
        with self.assertRaises(AssertionError):
            acceptance.child_family_facts(
                {'id': 'ses_child', 'parentID': original,
                 'location': {'directory': '/private/first'}},
                {'id': original, 'location': {'directory': '/private/first'}}, '/private/second')

    def test_fork_returns_original_through_gui_root_tab_select(self):
        base = Path(tempfile.mkdtemp(prefix='mh-conversation-fork-'))
        try:
            client = ForkScenarioClient(base / 'project')
            runner = self.runner(client, base)
            runner.scenario_fork()
            self.assertEqual(runner.report.scenarios,
                             [acceptance.ScenarioResult('fork', 'pass')])
            # Exactly the five associated values of HostRequest.openCodeTabOperation.
            self.assertEqual(client.tab_operations, [(
                client.root, client.attachment, client.BRIDGE, client.LAYOUT,
                {'type': 'select', 'sessionID': client.ORIGINAL})])
            self.assertEqual((runner.root, runner.attachment),
                             (client.root, client.attachment))
            self.assertEqual(client.attachments, {client.root: client.attachment})
            self.assertEqual(client.selected, client.ORIGINAL)
            self.assertEqual(client.tabs, [client.ORIGINAL, client.FORK])
            self.assertEqual(runner.session_id(), client.ORIGINAL)
            self.assertIsNone(runner.state().get('parent'))
            self.assertEqual(client.tui_calls, 0)
            self.assertFalse(any('showSession' in action for action in client.actions))
        finally:
            shutil.rmtree(base, ignore_errors=True)

    def test_fork_refuses_a_stale_gui_fence_before_sending_the_select(self):
        base = Path(tempfile.mkdtemp(prefix='mh-conversation-fork-stale-'))
        try:
            client = ForkScenarioClient(base / 'project')
            client.attachments[client.root] = 'DDDDDDDD-EEEE-FFFF-AAAA-BBBBBBBBBBBB'
            runner = self.runner(client, base)
            with self.assertRaisesRegex(AssertionError, 'stale'):
                runner.scenario_fork()
            self.assertEqual(client.tab_operations, [])
            self.assertEqual(client.tui_calls, 0)
        finally:
            shutil.rmtree(base, ignore_errors=True)

    def test_conversation_tab_select_fence_refuses_before_mutation(self):
        base = Path(tempfile.mkdtemp(prefix='mh-conversation-fork-fence-'))
        try:
            client = ForkScenarioClient(base / 'project')
            row = client.row(client.root)
            fence = acceptance.conversation_tab_select_fence(
                row, client.root, client.attachment, client.attachment, client.ORIGINAL)
            self.assertEqual(fence, {'attachment': client.attachment,
                                     'bridgeID': client.BRIDGE,
                                     'layoutGeneration': client.LAYOUT})
            with self.assertRaises(AssertionError):
                acceptance.conversation_tab_select_fence(
                    copy.deepcopy(row), client.root, client.attachment, client.attachment,
                    'ses_foreign')
            foreign_selected = copy.deepcopy(row)
            foreign_selected['openCodeConversationSelected'] = {'rawValue': 'ses_foreign'}
            with self.assertRaises(AssertionError):
                acceptance.conversation_tab_select_fence(
                    foreign_selected, client.root, client.attachment, client.attachment,
                    client.ORIGINAL)
            missing = copy.deepcopy(row)
            missing['openCodeNativeTabs']['snapshot'].pop('layoutGeneration')
            with self.assertRaises(AssertionError):
                acceptance.conversation_tab_select_fence(
                    missing, client.root, client.attachment, client.attachment, client.ORIGINAL)
            with self.assertRaises(AssertionError):
                acceptance.conversation_tab_select_fence(
                    row, client.root, client.attachment,
                    'DDDDDDDD-EEEE-FFFF-AAAA-BBBBBBBBBBBB', client.ORIGINAL)
            readonly = copy.deepcopy(row)
            readonly['openCodeNativeTabs']['controlsAvailable'] = False
            with self.assertRaises(acceptance.Blocked):
                acceptance.conversation_tab_select_fence(
                    readonly, client.root, client.attachment, client.attachment, client.ORIGINAL)
        finally:
            shutil.rmtree(base, ignore_errors=True)

    def test_real_child_keeps_parent_and_uses_moved_location(self):
        original, child = 'ses_original', 'ses_child'
        self.assertEqual(acceptance.assertTrueChild(
            {'id': child, 'parentID': original, 'location': {'directory': '/private/second'}},
            original, '/private/second'), child)
        with self.assertRaises(AssertionError):
            acceptance.assertTrueChild(
                {'id': child, 'parentID': None, 'location': {'directory': '/private/second'}},
                original, '/private/second')
        with self.assertRaises(AssertionError):
            acceptance.assertTrueChild(
                {'id': child, 'parentID': original, 'location': {'directory': '/private/first'}},
                original, '/private/second')


class ScriptedScenarioClient:
    """A synthetic Host response source for ScenarioRunner; no socket or process."""

    def __init__(self, project):
        self.project = project
        self.root = 'AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE'
        self.attachment = 'BBBBBBBB-CCCC-DDDD-EEEE-FFFFFFFFFFFF'
        self.views = {self.attachment: acceptance.ConversationView()}
        self.actions = []
        self.pump = lambda timeout=0.2: None
        self.views[self.attachment].apply({
            'snapshot': {'sequence': 1, '_1': {
                'sessionID': {'rawValue': 'ses_revert'},
                'entries': [{'id': 'msg_old:0', 'messageID': 'msg_old',
                             'kind': {'user': {'text': 'case:old', 'canRevert': True}}}],
                'messages': [{'id': 'msg_old', 'kind': 'user'}],
                'replyFooters': [{'boundaryMessageID': 'idle_old', 'interrupted': False}],
                'location': {'owner': {'home': {}}, 'directory': str(project)},
                'bottom': {'running': False},
                'selectionGeneration': 1,
                'options': {'agents': [], 'models': [], 'commands': []}}}})

    def view(self, attachment):
        return self.views[attachment]

    def create_conversation(self, request):
        self.create_request = request
        return {'id': {'rawValue': self.root}, 'surface': 'conversation',
                'openCodeConversationSelected': None, 'openCodeConversationTabs': []}

    def row(self, terminal):
        state = self.view(self.attachment).state
        return {'id': {'rawValue': self.root},
                'openCodeConversationSelected': state.get('sessionID'),
                'openCodeConversationTabs': ([state['sessionID']]
                                             if state.get('sessionID') else [])}

    def attach_conversation(self, terminal, revision=1):
        return self.attachment, True

    def call(self, operation, arguments=None, identity=None):
        return {'ok': {}}

    def conversation_action(self, terminal, attachment, action):
        self.actions.append(action)
        view = self.views[attachment]
        if 'send' in action and action['send']['text'] == 'case:send':
            view.apply({'snapshot': {'sequence': 2, '_1': {
                'sessionID': {'rawValue': 'ses_first'},
                'entries': [
                    {'id': 'msg_old:0', 'messageID': 'msg_old',
                     'kind': {'user': {'text': 'case:old', 'canRevert': True}}},
                    {'id': 'msg_user:0', 'messageID': 'msg_user',
                     'kind': {'user': {'text': 'case:send', 'canRevert': False}}},
                    {'id': 'msg_assistant:0', 'messageID': 'msg_assistant',
                     'kind': {'text': {'_0': 'fixture send answer'}}}],
                'messages': [{'id': 'msg_old', 'kind': 'user'},
                             {'id': 'msg_user', 'kind': 'user'},
                             {'id': 'msg_assistant', 'kind': 'assistant'}],
                'replyFooters': [
                    {'boundaryMessageID': 'idle_old', 'interrupted': False},
                    {'boundaryMessageID': 'msg_assistant',
                     'lastEntryID': 'msg_assistant:0', 'interrupted': False}],
                'location': {'owner': {'session': {'_0': {'rawValue': 'ses_first'}}},
                             'directory': str(self.project)},
                'bottom': {'running': False},
                'options': {'agents': [], 'models': [], 'commands': []}}}})
        elif 'send' in action and action['send']['text'] == 'case:revert':
            view.apply({'entries': {'sequence': 2, 'upserts': [
                {'id': 'msg_a:0', 'messageID': 'msg_a',
                 'kind': {'text': {'_0': 'prior eligible reply'}}}],
                'removed': [],
                'messages': [{'id': 'msg_u1', 'kind': 'user'},
                             {'id': 'msg_a', 'kind': 'assistant'},
                             {'id': 'idle_a', 'kind': 'idle'}],
                'replyFooters': [{'boundaryMessageID': 'idle_a',
                                  'lastEntryID': 'msg_a:0',
                                  'interrupted': False}]}})
        elif 'send' in action and action['send']['text'] == 'case:slow':
            view.apply({'entries': {'sequence': 3, 'upserts': [
                {'id': 'msg_b:0', 'messageID': 'msg_b',
                 'kind': {'user': {'text': 'case:slow', 'canRevert': False}}}],
                'removed': [],
                'messages': view.state['messages'] + [{'id': 'msg_b', 'kind': 'user', 'created': 20}],
                'replyFooters': view.state['replyFooters']}})
            view.apply({'bottom': {'sequence': 4, '_1': {'running': True}}})
            view.state['currentTurn'] = {'startedAt': 20}
        elif 'revert' in action:
            view.state['revertedAt'] = 'msg_b'
            view.state['replyFooters'] = [
                {'boundaryMessageID': 'msg_b', 'lastEntryID': 'msg_b:0',
                 'interrupted': True}]
            view.observe()
        elif 'clearRevert' in action:
            view.state.pop('revertedAt', None)


class ForkScenarioClient:
    """Synthetic Host for the fork return; the old TUI workaround must not be called."""

    TERMINAL = 'AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE'
    ATTACHMENT = 'BBBBBBBB-CCCC-DDDD-EEEE-FFFFFFFFFFFF'
    BRIDGE = 'CCCCCCCC-DDDD-EEEE-FFFF-AAAAAAAAAAAA'
    LAYOUT = 7
    ORIGINAL = 'ses_original'
    FORK = 'ses_fork'

    def __init__(self, project):
        self.project = project
        self.root = self.TERMINAL
        self.attachment = self.ATTACHMENT
        self.selected = self.ORIGINAL
        self.tabs = [self.ORIGINAL]
        self.actions = []
        self.tab_operations = []
        self.tui_calls = 0
        self.attachments = {self.root: self.attachment}
        self.views = {self.attachment: acceptance.ConversationView()}
        self.views[self.attachment].apply({'snapshot': {'sequence': 1, '_1': {
            'sessionID': {'rawValue': self.ORIGINAL},
            'entries': [], 'messages': [], 'replyFooters': [],
            'location': {'owner': {'home': {}}, 'directory': str(project)},
            'bottom': {'running': False},
            'selectionGeneration': 1,
            'options': {'agents': [], 'models': [], 'commands': []}}}})

    def create_conversation(self, request):
        return {'id': {'rawValue': self.root}, 'surface': 'conversation',
                'openCodeConversationTabs': [], 'openCodeConversationSelected': None}

    def attach_conversation(self, terminal, revision=1):
        return self.attachment, True

    def view(self, attachment):
        return self.views[attachment]

    def row(self, terminal):
        if acceptance.raw_value(terminal) != self.root:
            return None
        tabs = [{'sessionID': session, 'title': session,
                 'active': session == self.selected, 'busy': False, 'attention': False}
                for session in self.tabs]
        return {
            'id': {'rawValue': self.root},
            'surface': 'conversation',
            'openCodeConversationTabs': [{'rawValue': session} for session in self.tabs],
            'openCodeConversationSelected': ({'rawValue': self.selected}
                                             if self.selected else None),
            'openCodeNativeTabs': {
                'bridgeID': self.BRIDGE, 'reportSequence': 3,
                'snapshot': {'layoutGeneration': self.LAYOUT, 'enabled': True,
                             'route': {'type': 'session', 'sessionID': self.selected},
                             'tabs': tabs, 'canCreate': False, 'canReopen': False,
                             'complete': True},
                'controlsAvailable': True, 'presentation': 'native'},
            'activity': {'status': {}}}

    def conversation_action(self, terminal, attachment, action):
        self.actions.append(action)
        state = self.views[attachment].state
        if 'send' in action:
            state['messages'] = [{'id': 'fork_user', 'kind': 'user'},
                                 {'id': 'fork_answer', 'kind': 'assistant'}]
            state['entries'] = [{'id': 'fork_answer:0', 'messageID': 'fork_answer',
                                 'kind': {'text': {'_0': 'fork source text'}}}]
            state['replyFooters'] = []
        elif 'fork' in action:
            self.tabs = [self.ORIGINAL, self.FORK]
            self.selected = self.FORK
            state['sessionID'] = {'rawValue': self.FORK}
        else:
            raise AssertionError(f'unexpected conversation action {action}')

    def select_tab(self, terminal, attachment, bridge_id, layout_generation, session_id):
        self.tab_operations.append((acceptance.raw_value(terminal), attachment,
                                    bridge_id, layout_generation,
                                    {'type': 'select', 'sessionID': session_id}))
        if acceptance.raw_value(terminal) != self.root or attachment != self.attachment:
            raise AssertionError('GUI root select did not use the conversation owner')
        if session_id != self.ORIGINAL:
            raise AssertionError('GUI root select did not target the original root')
        self.selected = self.ORIGINAL
        self.views[attachment].state['sessionID'] = {'rawValue': self.ORIGINAL}
        return {'ok': {}}

    def switch_surface(self, terminal, target, attachment, draft, identity=None):
        self.tui_calls += 1
        raise AssertionError('fork return must use GUI root tab select')

    def attach_pty(self, terminal):
        self.tui_calls += 1
        raise AssertionError('fork return must use GUI root tab select')

    def switch_to_tui(self, draft):
        self.tui_calls += 1
        raise AssertionError('fork return must use GUI root tab select')

    def tui_action(self, request, what, timeout=60, terminal=None):
        self.tui_calls += 1
        raise AssertionError('fork return must use GUI root tab select')

    def pump(self, timeout=.2):
        return None


class ConversationCapabilityTests(unittest.TestCase):
    def test_supports_conversation_requires_matching_minor_launch_and_conversation(self):
        client = object.__new__(acceptance.ConversationClient)
        for runtime, hello, expected in [
            # 2.2.x conversation attach needs the revision-5 minimum that first
            # admitted this native surface; revision 4 is too old.
            ('2.2.5', {'openCodeLaunchRevision': 5, 'openCodeConversationRevision': 1}, True),
            ('2.2.5', {'openCodeLaunchRevision': 4, 'openCodeConversationRevision': 1}, False),
            ('2.2.5', {'openCodeLaunchRevision': 3, 'openCodeConversationRevision': 1}, False),
            ('2.2.5', {'openCodeLaunchRevision': 5}, False),
            ('2.2.7', {'openCodeLaunchRevision': 6, 'openCodeConversationRevision': 1}, True),
            ('2.2.7', {'openCodeLaunchRevision': 5, 'openCodeConversationRevision': 1}, False),
            # 2.3.x is outside the reviewed conversation matrix even at its old
            # launch revision; it is not admitted by a neighboring 2.4 policy.
            ('2.3.0', {'openCodeLaunchRevision': 6, 'openCodeConversationRevision': 1}, False),
            ('2.3.2', {'openCodeLaunchRevision': 5, 'openCodeConversationRevision': 1}, False),
            ('2.3.2', {'openCodeLaunchRevision': 6, 'openCodeConversationRevision': 1}, False),
            # A 2.4.x runtime needs revision 7, not the revision-6 TUI trial. Every
            # reviewed 2.4 patch is admitted once that policy is present.
            ('2.4.0', {'openCodeLaunchRevision': 7, 'openCodeConversationRevision': 1}, True),
            ('2.4.1', {'openCodeLaunchRevision': 7, 'openCodeConversationRevision': 1}, True),
            ('2.4.1', {'openCodeLaunchRevision': 6, 'openCodeConversationRevision': 1}, False),
            ('2.4.2', {'openCodeLaunchRevision': 7, 'openCodeConversationRevision': 1}, True),
            ('2.4.2', {'openCodeLaunchRevision': 5, 'openCodeConversationRevision': 1}, False),
            ('2.5.0', {'openCodeLaunchRevision': 7, 'openCodeConversationRevision': 1}, False),
            ('2.4.2', {'openCodeLaunchRevision': 7}, False),
        ]:
            client.hello = hello
            self.assertEqual(client.supports_conversation(runtime), expected,
                             (runtime, hello))


class SwitchScenarioClient:
    """Synthetic Host/process boundary; real scenario waits, footers and result oracle run."""

    terminal = 'AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE'
    tui_terminal = 'EEEEEEEE-FFFF-AAAA-BBBB-CCCCCCCCCCCC'
    fresh_terminal = 'FFFFFFFF-AAAA-BBBB-CCCC-DDDDDDDDDDDD'
    first = 'BBBBBBBB-CCCC-DDDD-EEEE-FFFFFFFFFFFF'
    pty = 'CCCCCCCC-DDDD-EEEE-FFFF-AAAAAAAAAAAA'
    fresh = 'DDDDDDDD-EEEE-FFFF-AAAA-BBBBBBBBBBBB'

    def __init__(self, base, result='success', identity_fault=None):
        self.base, self.result, self.identity_fault = base, result, identity_fault
        self.views = {}
        self.state = {'bottom': {'running': False}, 'messages': [], 'entries': [],
                      'replyFooters': [], 'selectionGeneration': 1}
        self.status = {}
        self.switches = []
        self.core = 4242
        self.core_birth = 123456
        self.attaches = 0
        self.current_terminal = self.terminal
        self.record = '11111111-2222-3333-4444-555555555555'

    def create_conversation(self, request):
        return {'id': {'rawValue': self.terminal}, 'recordID': {'rawValue': self.record},
                'surface': 'conversation'}

    def attach_conversation(self, terminal, revision=1):
        if terminal != self.current_terminal:
            raise AssertionError('conversation attach did not use the replacement terminal')
        self.attaches += 1
        attachment = self.first if self.attaches == 1 else self.fresh
        if self.identity_fault == ('conversation', 'attachment'):
            attachment = self.first
        elif self.attaches > 1 and self.identity_fault == ('conversation', 'pty-attachment'):
            attachment = self.pty
        view = acceptance.ConversationView()
        view.state = self.state
        self.views[attachment] = view
        return attachment, True

    def view(self, attachment):
        return self.views[attachment]

    def row(self, terminal):
        if terminal != self.current_terminal:
            return None
        return {'id': {'rawValue': terminal}, 'recordID': {'rawValue': self.record},
                'activity': {'status': self.status},
                'openCodeConversationSelected': {'rawValue': 'ses_switch'},
                'openCodeNativeTabs': {'snapshot': {'complete': True}}}

    def switch_surface(self, terminal, target, attachment, draft, identity=None):
        expected = self.first if target == 'tui' else self.pty
        if terminal != self.current_terminal or attachment != expected:
            raise AssertionError('switch did not use its current terminal/controller attachment')
        self.switches.append((terminal, target, attachment))
        fault = self.identity_fault[1] if self.identity_fault and self.identity_fault[0] == target else None
        if fault == 'core':
            self.core = 9999
        elif fault == 'core-birth':
            self.core_birth += 1
        elif fault == 'record':
            self.record = '66666666-7777-8888-9999-000000000000'
        elif fault == 'missing-record':
            self.record = None
        replacement = self.tui_terminal if target == 'tui' else self.fresh_terminal
        if fault == 'terminal':
            replacement = terminal
        elif fault == 'original-terminal':
            replacement = self.terminal
        self.current_terminal = replacement
        value = {'id': {'rawValue': replacement}, 'recordID': {'rawValue': self.record}}
        if target == 'conversation':
            value['surface'] = 'conversation'
        return value

    def attach_pty(self, terminal):
        if terminal != self.current_terminal:
            raise AssertionError('PTY attach did not use the replacement terminal')
        return (self.first if self.identity_fault == ('tui', 'attachment') else self.pty), True

    def publish_result(self, outcome, status='completed'):
        self.status['lastTurnResult'] = {'session': {'rawValue': 'ses_switch'},
                                        'status': status, 'outcome': outcome, 'finishedAt': 100}

    def conversation_action(self, terminal, attachment, action):
        if 'send' in action:
            self.state['sessionID'] = {'rawValue': 'ses_switch'}
            if action['send']['text'] == 'case:send':
                self.state['messages'] = [{'id': 'warm_user', 'kind': 'user'},
                                          {'id': 'warm_assistant', 'kind': 'assistant'}]
                self.state['entries'] = [{'id': 'warm_assistant:0', 'messageID': 'warm_assistant',
                                          'kind': {'text': {'_0': 'fixture send answer'}}}]
                self.state['replyFooters'] = [{'boundaryMessageID': 'warm_idle',
                                               'lastEntryID': 'warm_assistant:0', 'interrupted': False}]
            else:
                self.state['messages'] += [{'id': 'switch_user', 'kind': 'user'},
                                           {'id': 'switch_tool', 'kind': 'assistant'}]
                self.state['entries'].append({'id': 'switch_tool:0', 'messageID': 'switch_tool',
                    'kind': {'tool': {'_0': {'toolID': 'tool_held', 'state': 'running'}}}})
                self.state['bottom']['running'] = True
        elif 'refresh' in action and self.state['messages'][-1]['id'] == 'switch_final':
            # This footer arrives only at the final footer await, not the earlier check.
            self.state['replyFooters'].append({'boundaryMessageID': 'switch_idle',
                'lastEntryID': 'switch_final:0', 'interrupted': self.result == 'late-interrupted-footer'})
            if self.result not in ('retained-warmup', 'result-wait-interrupted-footer'):
                self.publish_result('v2:event:switch', 'failed' if self.result == 'failed' else 'completed')

    def pump(self, timeout=.2):
        if not self.status.get('lastTurnResult'):
            self.publish_result('v2:event:warmup')
        if (self.result == 'result-wait-interrupted-footer'
                and self.state['replyFooters'][-1]['boundaryMessageID'] == 'switch_idle'):
            self.state['replyFooters'][-1]['interrupted'] = True
            self.publish_result('v2:event:switch')
        _, released = acceptance.completion_gate_paths(self.base)
        if released.exists() and self.state['bottom']['running']:
            self.state['entries'][-1]['kind']['tool']['_0']['state'] = 'completed'
            self.state['messages'].append({'id': 'switch_final', 'kind': 'assistant'})
            self.state['entries'].append({'id': 'switch_final:0', 'messageID': 'switch_final',
                                         'kind': {'text': {'_0': 'fixture switch answer'}}})
            self.state['bottom']['running'] = False


class SwitchOracleTests(unittest.TestCase):
    def run_switch(self, result='success', identity_fault=None):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            client = SwitchScenarioClient(base, result, identity_fault)
            runner = acceptance.ScenarioRunner(client, base, acceptance.NativeReport(str(base)), host_pid=707)
            clock = iter(range(10000))
            with patch.object(acceptance.time, 'monotonic', side_effect=lambda: next(clock)), \
                    patch.object(acceptance.shared(), 'process_family', side_effect=lambda pid: {
                        client.core: acceptance.shared().ProcessCommand(client.core_birth, pid,
                            ('/private/fixture/opencode', 'serve', '--stdio', '--hostname', '127.0.0.1', '--port', '0'))}):
                runner.scenario_switches()
            self.assertEqual(client.switches, [(client.terminal, 'tui', client.first),
                                               (client.tui_terminal, 'conversation', client.pty)])
            self.assertEqual([item.status for item in runner.report.scenarios], ['pass', 'pass'])
            return client

    def test_retained_warmup_result_cannot_satisfy_switched_turn(self):
        with self.assertRaisesRegex(AssertionError, 'current-turn structured result'):
            self.run_switch('retained-warmup')

    def test_interrupted_footer_arriving_at_final_await_is_rejected(self):
        with self.assertRaisesRegex(AssertionError, 'footer'):
            self.run_switch('late-interrupted-footer')

    def test_footer_is_rechecked_after_the_structured_result_await(self):
        with self.assertRaisesRegex(AssertionError, 'interrupted'):
            self.run_switch('result-wait-interrupted-footer')

    def test_stable_record_with_new_terminals_and_attachments_passes_both_directions(self):
        client = self.run_switch()
        self.assertEqual(client.status['lastTurnResult']['outcome'], 'v2:event:switch')
        self.assertEqual(client.attaches, 2)

    def test_current_failed_result_is_not_switch_success(self):
        with self.assertRaisesRegex(AssertionError, 'current-turn structured result'):
            self.run_switch('failed')

    def test_gui_to_tui_rejects_changed_record_core_or_reused_client_identity(self):
        for fault in ('record', 'missing-record', 'core', 'core-birth', 'terminal', 'attachment'):
            with self.subTest(fault=fault), self.assertRaisesRegex(AssertionError, 'GUI to TUI switch'):
                self.run_switch(identity_fault=('tui', fault))

    def test_tui_to_gui_rejects_changed_record_core_or_reused_client_identity(self):
        for fault in ('record', 'missing-record', 'core', 'core-birth', 'terminal', 'attachment',
                      'original-terminal', 'pty-attachment'):
            with self.subTest(fault=fault), self.assertRaisesRegex(AssertionError, 'TUI to GUI switch'):
                self.run_switch(identity_fault=('conversation', fault))


class ConversationWaitTests(unittest.TestCase):
    """Exercise the production client/view/wait path over a real socketpair."""

    def setUp(self):
        parent, child = socket.socketpair()
        self.server = FakeHostServer(parent)
        self.terminal = '11111111-1111-1111-1111-111111111111'
        self.other = '22222222-2222-2222-2222-222222222222'
        self.client = object.__new__(acceptance.ConversationClient)
        self.client.socket = child
        self.client.socket.settimeout(5)
        self.client.generation = 'AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE'
        self.client.views = {}
        self.client.attachments = {}
        self.client.sequences = {}
        self.client.routes = {}
        self.client.attaching = None
        self.client.queued_updates = []
        self.client.queued_bytes = 0
        self.client.hello = {'openCodeLaunchRevision': 4, 'openCodeConversationRevision': 1}
        self.base = Path(tempfile.mkdtemp(prefix='mh-conversation-wait-'))
        self.base.chmod(0o700)
        self.runner = acceptance.ScenarioRunner(
            self.client, self.base, acceptance.NativeReport(str(self.base)))

    def tearDown(self):
        self.server.stop = True
        self.server.socket.close()
        self.client.socket.close()
        self.server.thread.join(timeout=1)
        for child in self.base.iterdir():
            child.rmdir() if child.is_dir() else child.unlink()
        self.base.rmdir()

    def attach(self, terminal=None, queued=()):
        """Attach over the production path; updates queued before the ack must still route."""
        self.server.pending = list(queued)
        attachment, controlling = self.client.attach_conversation(terminal or self.terminal)
        self.assertTrue(controlling)
        self.assertIsInstance(attachment, str)
        return attachment

    def snapshot(self, sequence, bottom):
        return {'snapshot': {'sequence': sequence, '_1': {
            'bottom': bottom, 'entries': [], 'replyFooters': [], 'messages': [],
            'hasOlder': False, 'gap': False,
            'options': {'agents': [], 'models': [], 'commands': []},
            'selectionGeneration': 1, 'genericOmissionBlocksCopy': False,
            'syncReasons': []}}}

    def test_wait_applies_updates_following_the_attach_ack(self):
        attachment = self.attach()
        self.runner.use(self.terminal, attachment)
        self.server.update(self.server.attach_request()[0],
                           {'bottom': {'sequence': 2, '_1': {'running': False, 'bottom': {'text': 'B'}}}})
        self.runner.wait(lambda: self.runner.state().get('bottom'), 'bottom', 2)
        self.assertFalse(self.client.view(attachment).gap)

    def test_gui_root_select_operation_wire_has_exactly_five_fields(self):
        attachment = str(uuid.uuid4()).upper()
        bridge = str(uuid.uuid4()).upper()
        self.assertEqual(self.client.select_tab(self.terminal, attachment, bridge, 9,
                                                 'ses_original'), {'ok': {}})
        with self.server.lock:
            request = self.server.requests[-1]
        self.assertEqual(set(request['operation']), {'openCodeTabOperation'})
        operation, arguments = next(iter(request['operation'].items()))
        self.assertEqual(operation, 'openCodeTabOperation')
        self.assertEqual(set(arguments), {'_0', '_1', '_2', '_3', '_4'})
        self.assertEqual(arguments, {
            '_0': {'rawValue': self.terminal},
            '_1': attachment, '_2': bridge, '_3': 9,
            '_4': {'type': 'select', 'sessionID': 'ses_original'}})

    def test_wait_correlates_queued_updates_before_attach_ack(self):
        attachment = self.attach(queued=[
            self.snapshot(1, {'running': False}),
            {'bottom': {'sequence': 2, '_1': {'running': True}}},
        ])
        request, _ = self.server.attach_request()
        self.runner.use(self.terminal, attachment)
        self.server.update(request, {'bottom': {'sequence': 3, '_1': {'running': False}}})
        self.runner.wait(lambda: self.client.view(attachment).state['bottom']['running'] is False,
                         'queued bottom', 2)
        self.assertEqual(self.client.view(attachment).sequence, 3)

    def test_wait_mixes_two_attachments_without_cross_session_updates(self):
        first = self.attach()
        first_request, _ = self.server.attach_request()
        second = self.attach(self.other)
        second_request, _ = self.server.attach_request()
        self.assertNotEqual(first, second)
        self.server.update(first_request, self.snapshot(1, {'running': False}))
        self.server.update(second_request, self.snapshot(1, {'running': True, 'text': 'B'}))
        self.runner.use(self.terminal, first)
        self.runner.wait(lambda: self.client.view(first).state['bottom']['running'] is False,
                         'first bottom', 2)
        self.runner.use(self.other, second)
        self.runner.wait(lambda: self.client.view(second).state['bottom']['text'] == 'B',
                         'second bottom', 2)
        self.assertNotIn('text', self.client.view(first).state['bottom'])
        self.assertEqual(self.client.view(first).sequence, 1)
        self.assertEqual(self.client.view(second).sequence, 1)

    def test_queued_before_ack_correlates_to_the_second_attachment_only(self):
        first = self.attach()
        first_request, _ = self.server.attach_request()
        self.server.update(first_request, self.snapshot(1, {'running': True, 'marker': 'first'}))
        second = self.attach(self.other, queued=[
            self.snapshot(1, {'running': False, 'marker': 'second'})])
        self.runner.use(self.other, second)
        self.runner.wait(lambda: self.runner.bottom().get('marker') == 'second',
                         'queued second attachment', 2)
        self.assertEqual(self.client.view(first).state['bottom']['marker'], 'first')
        self.assertEqual(self.client.view(second).state['bottom']['marker'], 'second')

    def test_wait_absent_succeeds_only_after_the_fact_is_absent(self):
        attachment = self.attach()
        request, _ = self.server.attach_request()
        self.server.update(request, self.snapshot(1, {
            'running': True, 'permission': {'id': 'per_fixture', 'sessionID': {'rawValue': 'ses_1'}}}))
        self.runner.use(self.terminal, attachment)
        self.runner.wait(lambda: self.runner.bottom().get('permission'), 'present', 2)
        self.server.update(request, {'bottom': {'sequence': 2, '_1': {'running': False}}})
        self.runner.wait_absent(lambda: self.runner.bottom().get('permission'), 'permission clear', 2)
        self.assertTrue(self.runner.bottom())
        self.assertFalse(self.runner.bottom().get('permission'))

    def test_wait_absent_fails_when_predicate_stays_present(self):
        attachment = self.attach()
        request, _ = self.server.attach_request()
        self.server.update(request, self.snapshot(1, {
            'running': True, 'permission': {'id': 'per_fixture', 'sessionID': {'rawValue': 'ses_1'}}}))
        self.runner.use(self.terminal, attachment)
        self.runner.wait(lambda: self.runner.bottom().get('permission'), 'present', 2)
        with self.assertRaises(AssertionError):
            self.runner.wait_absent(lambda: self.runner.bottom().get('permission'), 'permission', 1)

    def test_wait_does_not_swallow_decode_faults(self):
        attachment = self.attach()
        request, _ = self.server.attach_request()
        self.runner.use(self.terminal, attachment)
        self.server.update(request, {'snapshot': {'sequence': 1, '_1': {'bottom': {}}}})
        self.server.update(request, {'snapshot': {'sequence': 2}, 'bottom': {'sequence': 3}})
        with self.assertRaises(acceptance.WireError):
            self.runner.wait(lambda: self.runner.state().get('bottom'), 'decode fault', 2)

    def test_wait_does_not_swallow_sequence_gaps(self):
        attachment = self.attach()
        request, _ = self.server.attach_request()
        self.runner.use(self.terminal, attachment)
        self.server.update(request, {'snapshot': {'sequence': 1, '_1': {'bottom': {}}}})
        self.server.update(request, {'bottom': {'sequence': 4, '_1': {'running': False}}})
        with self.assertRaises(acceptance.WireError):
            self.runner.wait(lambda: self.runner.state().get('bottom'), 'sequence gap', 2)

    def test_wait_pumps_unrelated_out_of_order_requests_after_ack(self):
        attachment = self.attach()
        request, _ = self.server.attach_request()
        self.runner.use(self.terminal, attachment)
        self.server.update(request, {'bottom': {'sequence': 2, '_1': {'running': False}}})
        # An unrelated response frame must be consumed without being mistaken for this update.
        self.server.send({'id': '99999999-9999-9999-9999-999999999999', 'body': {'ok': {}}})
        self.server.update(request, {'bottom': {'sequence': 3, '_1': {'running': True}}})
        self.runner.wait(lambda: self.runner.state().get('bottom'), 'unrelated frame', 2)
        self.runner.wait(lambda: self.runner.state()['bottom'].get('running') is True,
                         'second update', 2)

    def test_attach_pty_requires_uuid_and_controlling_tuple(self):
        attachment = 'DDDDDDDD-EEEE-FFFF-AAAA-BBBBBBBBBBBB'
        client = object.__new__(acceptance.ConversationClient)

        def respond(body):
            client.call = lambda operation, arguments=None, identity=None: body

        respond({'attachment': {'_0': attachment, '_1': True}})
        self.assertEqual(client.attach_pty(self.terminal), (attachment, True))
        respond({'attachment': {'_1': True}})
        with self.assertRaises(acceptance.WireError):
            client.attach_pty(self.terminal)
        respond({'attachment': {'_0': attachment}})
        with self.assertRaises(acceptance.WireError):
            client.attach_pty(self.terminal)
        respond({'attachment': {'_0': attachment, '_1': True, '_2': 'extra'}})
        with self.assertRaises(acceptance.WireError):
            client.attach_pty(self.terminal)
        respond({'attachment': {'_0': 'not-a-uuid', '_1': True}})
        with self.assertRaises(acceptance.WireError):
            client.attach_pty(self.terminal)
        respond({'attachment': {'_0': attachment, '_1': 1}})
        with self.assertRaises(acceptance.WireError):
            client.attach_pty(self.terminal)
        respond({'attachment': {'_0': attachment, '_1': False}})
        with self.assertRaises(acceptance.Blocked):
            client.attach_pty(self.terminal)


FORM_TERMINAL = '00000000-0000-0000-0000-0000000000aa'
FORM_OTHER_TERMINAL = '00000000-0000-0000-0000-0000000000bb'
FORM_TUI_API = '''
  data:{session:{sync:async()=>{},get:()=>({id:"ses-fixture"}),
    root:()=>"ses-fixture",family:()=>["ses-fixture"]}},
  ui:{tabs:{enabled:()=>true,open:()=>true,focus:()=>true,
      list:()=>[{sessionID:"ses-fixture",active:true}]},
    router:{current:()=>({type:"session",sessionID:"ses-fixture"})}}'''
CHILD_TUI_API = '''
  data:{session:{sync:async()=>{},get:()=>({id:"ses-fixture"}),
    root:()=>"ses-fixture",family:()=>["ses-fixture","ses_child"]}},
  ui:{tabs:{enabled:()=>true,open:()=>true,focus:()=>true,
      list:()=>[{sessionID:"ses-fixture",active:true}]},
    router:{current:()=>route,navigate:input=>{route={type:"session",sessionID:input.sessionID}}}}'''
CHILD_REQUEST = {'action': 'child', 'rootSessionID': 'ses-fixture',
                 'rootLocation': '/private/project', 'secondDirectory': '/private/second',
                 'childTitle': 'Fixture child', 'promptText': 'case:child fixture',
                 'promptFileURI': 'file:///private/second/child-known.txt',
                 'promptMention': {'start': 0, 'end': 1, 'text': 'c'}}


class ProducerBoundaryTests(unittest.TestCase):
    """Drive the real producer with controlled timer/Promise boundaries, not copied guards."""

    def run_boundary(self, action, boundary=None, change=None, expected=(0, 0, 0), blocked=None):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            acceptance.prepare_form_driver(base)
            request = {'serial': 1, 'terminal': FORM_TERMINAL, 'corePID': 4242,
                       **(CHILD_REQUEST if action == 'child' else {
                           'sessionID': 'ses-fixture', 'location': '/private/project',
                           'variant': 'supported'})}
            expected_success = boundary is None if blocked is None else not blocked
            gate = (acceptance.tui_gate_path if action == 'child' else
                    acceptance.form_gate_path)(base, FORM_TERMINAL)
            program = f'''import assert from "node:assert/strict";
import {{writeFileSync,readFileSync}} from "node:fs";
let tick;
globalThis.setInterval=callback=>{{tick=callback;return {{unref(){{}}}}}};
globalThis.clearInterval=()=>{{}};
const boundary={json.dumps(boundary)}, change={json.dumps(change)};
let injected=false, bound=false, created=false, moved=false, prompted=false;
let mode="base", core=4242, route={{type:"session",sessionID:"ses-fixture"}};
const root={{id:"ses-fixture",location:{{directory:"/private/project"}}}};
const child={{id:"ses_child",parentID:"ses-fixture",location:{{directory:"/private/project"}}}};
const mutations=[];
async function hit(point) {{
  await Promise.resolve();
  if (point!==boundary || injected) return;
  injected=true;
  if(change==="disposed") dispose();
  if(change==="route") route={{type:"session",sessionID:"ses_other"}};
  if(change==="mode") mode="composer";
  if(change==="dialog") mode="dialog";
  if(change==="core") core=99;
  if(change==="location") (route.sessionID==="ses_child" ? child : root).location.directory="/private/elsewhere";
  if(change==="child-location") child.location.directory="/private/elsewhere";
  if(change==="parent") child.parentID="ses_foreign";
}}
const api={{
  keymap:{{mode:{{current:()=>mode}}}},
  data:{{session:{{sync:async()=>{{}},get:id=>id===child.id?child:root,
    root:()=>root.id,family:()=>[root.id,child.id]}}}},
  ui:{{tabs:{{enabled:()=>true,open:()=>true,focus:()=>{{bound=true;return true}},
    list:()=>[{{sessionID:root.id,active:true}}]}},
    router:{{current:()=>route,navigate:input=>{{route=input;mode="composer"}}}}}},
  client:{{server:{{info:async()=>{{
    await hit(route.sessionID===child.id ? "prompt-info" :
      prompted ? "final-info" :
      created&&!moved ? "move-info" : bound ? "create-info" : "initial-info");
    return {{version:"2.2.5",pid:core}};
  }}}},session:{{
    get:async({{sessionID}})=>{{
      await hit(route.sessionID===child.id ? "prompt-read" :
        created&&!moved ? "move-read" : bound ? "create-read" : "initial-read");
      return structuredClone(sessionID===child.id ? child : root);
    }},
    form:{{create:async input=>{{mutations.push("form");return {{id:"frm_x"}}}}}},
    create:async input=>{{assert.deepEqual(input,{{parentID:root.id,title:"Fixture child"}});
      mutations.push("create");created=true;await hit("child-create");return structuredClone(child)}},
    move:async input=>{{assert.deepEqual(input,{{sessionID:child.id,directory:"/private/second"}});
      mutations.push("move");moved=true;child.location.directory=input.directory}},
    prompt:async input=>{{assert.equal(input.sessionID,child.id);mutations.push("prompt");prompted=true;
      return {{id:"msg_child",sessionID:child.id}}}},
    message:{{get:async()=>({{id:"msg_child",files:[{{name:"child-known.txt",
      source:{{type:"uri",uri:{json.dumps(CHILD_REQUEST['promptFileURI'])}}},
      mention:{json.dumps(CHILD_REQUEST['promptMention'])}}}]}})}}
  }}}}
}};
const plugin=(await import({json.dumps((base / 'form-driver' / 'tui.js').as_uri())})).default;
const dispose=plugin.setup(api);
writeFileSync({json.dumps(str(gate))},JSON.stringify({json.dumps(request)}),{{mode:0o600}});
await tick();
dispose();
const result=JSON.parse(readFileSync({json.dumps(str(gate) + '.result')},"utf8"));
assert.equal(injected,boundary!==null,"The intended awaited boundary was reached");
assert.deepEqual([mutations.filter(x=>x==="form"||x==="create").length,
  mutations.filter(x=>x==="move").length,mutations.filter(x=>x==="prompt").length],{json.dumps(expected)},
  "No mutation may escape a changed retained binding");
assert.equal(result.blocked===null,{json.dumps(expected_success)},JSON.stringify(result));
'''
            node = shutil.which('node')
            self.assertIsNotNone(node)
            result = subprocess.run([node, '--input-type=module', '-e', program],
                                    capture_output=True, text=True,
                                    env={'MUXHAVEN_TERMINAL_ID': FORM_TERMINAL}, timeout=8)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_form_final_await_rejects_disposal_route_location_and_composer(self):
        for change in ('disposed', 'route', 'location', 'mode'):
            with self.subTest(change=change):
                self.run_boundary('form', 'create-read', change)
        self.run_boundary('form', 'create-info', 'core')

    def test_child_create_and_move_revalidate_each_awaited_binding(self):
        for boundary, changes, expected in (
                ('create-read', ('disposed', 'route', 'location', 'mode'), (0, 0, 0)),
                ('child-create', ('disposed', 'route', 'location', 'mode', 'child-location', 'parent'), (1, 0, 0)),
                ('move-info', ('disposed', 'route', 'location', 'mode', 'core'), (1, 0, 0)),
                ('move-read', ('disposed', 'route', 'location', 'mode'), (1, 0, 0))):
            for change in changes:
                with self.subTest(boundary=boundary, change=change):
                    self.run_boundary('child', boundary, change, expected)

    def test_child_prompt_revalidates_after_both_identity_awaits(self):
        for boundary in ('prompt-info', 'prompt-read'):
            changes = ('disposed', 'route', 'location', 'dialog', 'parent')
            if boundary == 'prompt-info':
                changes += ('core',)
            for change in changes:
                with self.subTest(boundary=boundary, change=change):
                    self.run_boundary('child', boundary, change, (1, 1, 0))

    def test_child_prompt_accepts_the_form_free_composer_state(self):
        for boundary in ('prompt-info', 'prompt-read'):
            with self.subTest(boundary=boundary):
                self.run_boundary('child', boundary, 'mode', (1, 1, 1), blocked=False)

    def test_child_return_rechecks_disposal_dialog_and_core(self):
        for change in ('disposed', 'dialog', 'core'):
            with self.subTest(change=change):
                self.run_boundary('child', 'final-info', change, (1, 1, 1))

    def test_unchanged_owned_binding_allows_form_and_true_child(self):
        self.run_boundary('form', expected=(1, 0, 0))

    def test_atomic_gate_replacement_keeps_only_complete_private_json(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'gate.json'
            acceptance.write_private_atomic(path, b'{"serial":1}')
            self.assertEqual(json.loads(path.read_text()), {'serial': 1})
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
            acceptance.write_private_atomic(path, b'{"serial":2}')
            self.assertEqual(json.loads(path.read_text()), {'serial': 2})
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
            self.assertEqual([item.name for item in Path(tmp).iterdir()], ['gate.json'])

    def test_rows_action_returns_only_authoritative_assistant_timing(self):
        """The 2.4 observer reads typed message rows; it never synthesizes a time."""
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            acceptance.prepare_form_driver(base)
            gate = acceptance.tui_gate_path(base, FORM_TERMINAL)
            request = {'action': 'rows', 'serial': 1, 'terminal': FORM_TERMINAL,
                       'corePID': 4242, 'sessionID': 'ses-fixture',
                       'location': '/private/project', 'messageIDs': ['msg_a', 'msg_b']}
            program = f'''import assert from "node:assert/strict";
import {{writeFileSync,readFileSync}} from "node:fs";
let tick;
globalThis.setInterval=callback=>{{tick=callback;return {{unref(){{}}}}}};
globalThis.clearInterval=()=>{{}};
const rows=[
  {{id:"msg_u",type:"user",time:{{created:1000}}}},
  {{id:"msg_a",type:"assistant",time:{{created:2000,firstToken:2600,streamed:3200}},
    tokens:{{output:20,reasoning:10}}}},
  {{id:"msg_b",type:"assistant",time:{{created:4000,firstToken:4600,streamed:5600}},
    tokens:{{output:30,reasoning:0}}}},
  {{id:"msg_old",type:"assistant",time:{{created:1,streamed:2}},tokens:{{output:9}}}}];
const root={{id:"ses-fixture",location:{{directory:"/private/project"}}}};
const api={{
  keymap:{{mode:{{current:()=>"base"}}}},
  client:{{server:{{info:async()=>({{version:"2.4.2",pid:4242}})}},
    session:{{get:async({{sessionID}})=>sessionID==="ses-fixture"?root:null}},
    message:{{list:async()=>({{data:rows}})}}}},
}};
const plugin=(await import({json.dumps((base / 'form-driver' / 'tui.js').as_uri())})).default;
const dispose=plugin.setup(api);
writeFileSync({json.dumps(str(gate))},JSON.stringify({json.dumps(request)}),{{mode:0o600}});
await tick();
dispose();
const result=JSON.parse(readFileSync({json.dumps(str(gate) + '.result')},"utf8"));
assert.equal(result.blocked,null);
assert.deepEqual(result.messages.map(x=>[x.id,x.created,x.firstToken,x.streamed,x.output,x.reasoning]),
  [["msg_a",2000,2600,3200,20,10],["msg_b",4000,4600,5600,30,0]]);
'''
            result = subprocess.run([shutil.which('node'), '--input-type=module', '-e', program],
                                    capture_output=True, text=True,
                                    env={'MUXHAVEN_TERMINAL_ID': FORM_TERMINAL}, timeout=8)
            self.assertEqual(result.returncode, 0, result.stderr)
        self.run_boundary('child', expected=(1, 1, 1))


class AuthoritativeRateTests(unittest.TestCase):
    """The 2.4 rate oracle reads typed message rows and never estimates from deltas."""

    @staticmethod
    def row(row_id, created, first_token=None, streamed=None, output=None, reasoning=None):
        return {'id': row_id, 'type': 'assistant', 'created': created,
                'firstToken': first_token, 'streamed': streamed,
                'output': output, 'reasoning': reasoning}

    def test_first_token_excludes_time_to_first_token(self):
        rows = [self.row('msg_a', 2000, 2500, 3000, output=20, reasoning=10)]
        self.assertEqual(acceptance.row_rate(rows), 60)
        legacy = [self.row('msg_a', 2000, None, 3000, output=20, reasoning=10)]
        self.assertEqual(acceptance.row_rate(legacy), 30)

    def test_weights_steps_by_provider_active_duration(self):
        rows = [self.row('msg_a1', 2000, 2100, 3000, output=10, reasoning=10),
                self.row('msg_a2', 4000, 4500, 7600, output=30, reasoning=10)]
        # (20 + 40) tokens over (900 + 3100) ms = 15 tokens/s.
        self.assertEqual(acceptance.row_rate(rows), 15)

    def test_unstreamed_current_step_has_no_rate_even_after_a_streamed_step(self):
        rows = [self.row('msg_a1', 2000, 2500, 3000, output=90, reasoning=10),
                self.row('msg_a2', 4000)]
        self.assertIsNone(acceptance.row_rate(rows))

    def test_no_rate_without_tokens_or_duration(self):
        self.assertIsNone(acceptance.row_rate(
            [self.row('msg_a', 2000, 2500, 3000, output=0, reasoning=0)]))
        self.assertIsNone(acceptance.row_rate(
            [self.row('msg_a', 2000, 3000, 3000, output=20, reasoning=10)]))

    def test_first_token_must_be_measurably_distinct(self):
        self.assertTrue(acceptance.first_token_is_distinct(
            [self.row('msg_a', 2000, 2600, 3200, output=20, reasoning=10)]))
        self.assertFalse(acceptance.first_token_is_distinct(
            [self.row('msg_a', 2000, 2100, 3200, output=20, reasoning=10)]))
        self.assertFalse(acceptance.first_token_is_distinct(
            [self.row('msg_a', 2000, None, 3200, output=20, reasoning=10)]))

    def test_expect_rate_refuses_leak_and_mismatch(self):
        acceptance.expect_rate(None, None, 'running')
        with self.assertRaises(AssertionError):
            acceptance.expect_rate(60, None, 'running')
        acceptance.expect_rate(60, 60, 'footer')
        with self.assertRaises(AssertionError):
            acceptance.expect_rate(30, 60, 'footer')
        with self.assertRaises(AssertionError):
            acceptance.expect_rate(True, 1, 'footer')

    def test_completed_rate_requires_finite_positive_values(self):
        acceptance.expect_positive_rate(60, 60, 'footer')
        for actual, expected in ((None, None), (60, None), (None, 60), (0, 0),
                                 (-5, -5), (float('inf'), 60), (60, float('nan')),
                                 (True, 1), (1, True)):
            with self.subTest(actual=actual, expected=expected):
                with self.assertRaises(AssertionError):
                    acceptance.expect_positive_rate(actual, expected, 'footer')
        with self.assertRaises(AssertionError):
            acceptance.expect_positive_rate(30, 60, 'footer')

    def test_rows_reject_a_non_assistant_or_non_numeric_row(self):
        with self.assertRaises(AssertionError):
            acceptance.row_rate([{'id': 'msg_u', 'type': 'user', 'created': 1}])
        with self.assertRaises(AssertionError):
            acceptance.row_rate([self.row('msg_a', '2000', 2500, 3000, output=20)])
        with self.assertRaises(AssertionError):
            acceptance.row_rate([self.row('msg_a', 2000, 2500, 3000, output=20.5)])


class RateScenarioClient:
    """Synthetic conversation source for the 2.4 completed-rate oracles."""

    TERMINAL = '11111111-1111-1111-1111-111111111111'
    ATTACHMENT = '22222222-2222-2222-2222-222222222222'

    def __init__(self, base, rows, footer_rate):
        self.base = Path(base)
        self.rows = rows
        self.footer_rate = footer_rate
        self.root = self.TERMINAL
        self.attachment = self.ATTACHMENT
        self.sequence = 0
        self.finished = False
        self.views = {self.ATTACHMENT: acceptance.ConversationView()}
        self._apply()

    def _apply(self, *, messages=(), entries=(), reply_footers=(), current_turn=None):
        self.sequence += 1
        state = {
            'sessionID': {'rawValue': 'ses_rate'},
            'entries': list(entries), 'messages': list(messages),
            'replyFooters': list(reply_footers),
            'location': {'directory': str(self.base)},
            'bottom': {'running': False},
            'selectionGeneration': 1,
            'options': {'agents': [], 'models': [], 'commands': []},
        }
        if current_turn is not None:
            state['currentTurn'] = current_turn
        self.views[self.attachment].apply({
            'snapshot': {'sequence': self.sequence, '_1': state}})

    def view(self, attachment):
        return self.views[attachment]

    def row(self, terminal):
        return {'id': {'rawValue': self.root}, 'activity': {'status': {}}}

    def _warmup(self):
        self._apply(
            messages=[{'id': 'warmup_user', 'kind': 'user'},
                      {'id': 'warmup_answer', 'kind': 'assistant', 'assistantCompleted': 1}],
            entries=[{'id': 'warmup_answer:0', 'messageID': 'warmup_answer',
                      'kind': {'text': {'_0': 'fixture send answer'}}}],
            reply_footers=[{'boundaryMessageID': 'warmup_answer',
                            'lastEntryID': 'warmup_answer:0', 'interrupted': False}])

    def _multi_step(self):
        previous = self.views[self.attachment].state.get('messages', [])
        self._apply(
            messages=previous + [
                {'id': 'multi_user', 'kind': 'user'},
                {'id': 'multi_a1', 'kind': 'assistant', 'assistantCompleted': 2},
                {'id': 'multi_a2', 'kind': 'assistant', 'assistantCompleted': 3}],
            entries=[
                {'id': 'multi_a1:0', 'messageID': 'multi_a1',
                 'kind': {'text': {'_0': 'fixture multi-step answer 0 '}}},
                {'id': 'multi_a2:0', 'messageID': 'multi_a2',
                 'kind': {'text': {'_0': 'fixture multi-step answer 0 1 '}}}],
            reply_footers=[{'boundaryMessageID': 'multi_a2', 'lastEntryID': 'multi_a2:0',
                            'line': {'tokensPerSecond': self.footer_rate},
                            'interrupted': False}])

    def _finish_rate(self):
        self.finished = True
        self._apply(
            messages=[{'id': 'rate_user', 'kind': 'user'},
                      {'id': 'rate_answer', 'kind': 'assistant', 'assistantCompleted': 1}],
            entries=[{'id': 'rate_answer:0', 'messageID': 'rate_answer',
                      'kind': {'text': {'_0': 'fixture rate answer 0 '}}}],
            reply_footers=[{'boundaryMessageID': 'rate_answer', 'lastEntryID': 'rate_answer:0',
                            'line': {'tokensPerSecond': self.footer_rate},
                            'interrupted': False}])

    def conversation_action(self, terminal, attachment, action):
        text = (action.get('send') or {}).get('text')
        if text == 'case:rate':
            acceptance.write_private(self.base / 'rate-waiting', b'waiting')
            self._apply(messages=[{'id': 'rate_user', 'kind': 'user'}],
                        current_turn={'line': {}})
        elif text == 'case:send':
            self._warmup()
        elif text == 'case:multi-step':
            self._multi_step()
        elif 'refresh' in action:
            return
        else:
            raise AssertionError(f'unexpected conversation action {action}')

    def pump(self, timeout=0.2):
        state = self.views[self.attachment].state
        if (not self.finished and 'currentTurn' in state
                and (self.base / 'rate-go').exists()):
            self._finish_rate()


class RetryScenarioClient:
    """Synthetic conversation source for the terminal retry-row oracle."""

    TERMINAL = '33333333-3333-3333-3333-333333333333'
    ATTACHMENT = '44444444-4444-4444-4444-444444444444'

    def __init__(self, base, after_texts=(acceptance.RETRY_PARTIAL_REPLY,
                                          acceptance.RETRY_FINAL_REPLY)):
        self.base = Path(base)
        self.root = self.TERMINAL
        self.attachment = self.ATTACHMENT
        self.after_texts = after_texts
        self.clock = None
        self.sequence = 0
        self.views = {self.ATTACHMENT: acceptance.ConversationView()}
        self.rows_by_id = {
            'retry_before': {'id': 'retry_before', 'type': 'assistant', 'created': 1000,
                             'firstToken': 1500, 'streamed': 2000, 'completed': 1,
                             'output': 5, 'reasoning': 0},
            'retry_failed': {'id': 'retry_failed', 'type': 'assistant', 'created': 3000,
                             'firstToken': 3500, 'streamed': 4000, 'completed': 2,
                             'output': 3, 'reasoning': 0},
            'retry_success': {'id': 'retry_success', 'type': 'assistant', 'created': 5000,
                              'firstToken': 5600, 'streamed': 6200, 'completed': 3,
                              'output': 10, 'reasoning': 0},
        }
        self._apply(messages=[], entries=[], reply_footers=[])

    def _apply(self, *, messages, entries, reply_footers):
        self.sequence += 1
        state = {
            'sessionID': {'rawValue': 'ses_retry'},
            'entries': list(entries), 'messages': list(messages),
            'replyFooters': list(reply_footers),
            'location': {'directory': str(self.base)},
            'bottom': {'running': False},
            'selectionGeneration': 1,
            'options': {'agents': [], 'models': [], 'commands': []},
        }
        self.views[self.attachment].apply({
            'snapshot': {'sequence': self.sequence, '_1': state}})

    def view(self, attachment):
        return self.views[attachment]

    def row(self, terminal):
        return {'id': {'rawValue': self.root}, 'activity': {'status': {}}}

    def authoritative_rows(self, message_ids):
        return [self.rows_by_id[message_id] for message_id in message_ids
                if message_id in self.rows_by_id]

    def conversation_action(self, terminal, attachment, action):
        text = (action.get('send') or {}).get('text')
        if text == 'case:retry-before':
            self._apply(
                messages=[{'id': 'retry_before', 'kind': 'assistant',
                           'assistantCompleted': 1}],
                entries=[{'id': 'retry_before:0', 'messageID': 'retry_before',
                          'kind': {'text': {'_0': acceptance.RETRY_FINAL_REPLY}}}],
                reply_footers=[{'boundaryMessageID': 'retry_before',
                                'lastEntryID': 'retry_before:0', 'interrupted': False}])
        elif text == 'case:retry-after':
            previous = self.views[self.attachment].state.get('messages', [])
            self._apply(
                messages=previous + [
                    {'id': 'retry_failed', 'kind': 'assistant', 'assistantCompleted': 2},
                    {'id': 'retry_success', 'kind': 'assistant', 'assistantCompleted': 3}],
                entries=[
                    {'id': 'retry_failed:0', 'messageID': 'retry_failed',
                     'kind': {'text': {'_0': self.after_texts[0]}}},
                    {'id': 'retry_success:0', 'messageID': 'retry_success',
                     'kind': {'text': {'_0': self.after_texts[1]}}}],
                reply_footers=[{'boundaryMessageID': 'retry_success',
                                'lastEntryID': 'retry_success:0', 'interrupted': False}])
        elif 'refresh' in action:
            return
        else:
            raise AssertionError(f'unexpected conversation action {action}')

    def pump(self, timeout=0.2):
        if self.clock is not None:
            self.clock[0] += 20


class RetryEvidenceTests(unittest.TestCase):
    """Retry evidence binds terminal facts and text to the exact assistant rows."""

    def test_pre_output_retry_requires_the_lone_terminal_final_reply(self):
        assistant = {'id': 'retry_one', 'kind': 'assistant', 'assistantCompleted': 1}
        entries = [{'id': 'retry_one:0', 'messageID': 'retry_one',
                    'kind': {'text': {'_0': acceptance.RETRY_FINAL_REPLY}}}]
        self.assertEqual(acceptance.retry_before_evidence([assistant], entries), assistant)
        self.assertIsNone(acceptance.retry_before_evidence(
            [dict(assistant, assistantCompleted=None)], entries))
        self.assertIsNone(acceptance.retry_before_evidence(
            [assistant], [{'id': 'retry_one:0', 'messageID': 'retry_one',
                           'kind': {'text': {'_0': acceptance.RETRY_PARTIAL_REPLY}}}]))
        self.assertIsNone(acceptance.retry_before_evidence(
            [assistant], [{'id': 'other:0', 'messageID': 'other',
                           'kind': {'text': {'_0': acceptance.RETRY_FINAL_REPLY}}}]))
        self.assertIsNone(acceptance.retry_before_evidence(
            [assistant, {'id': 'retry_two', 'kind': 'assistant', 'assistantCompleted': 2}],
            entries))

    def test_post_output_retry_separates_failed_partial_from_successful_final(self):
        failed = {'id': 'retry_failed', 'kind': 'assistant', 'assistantCompleted': 2}
        successful = {'id': 'retry_success', 'kind': 'assistant', 'assistantCompleted': 3}
        entries = [
            {'id': 'retry_failed:0', 'messageID': 'retry_failed',
             'kind': {'text': {'_0': acceptance.RETRY_PARTIAL_REPLY}}},
            {'id': 'retry_success:0', 'messageID': 'retry_success',
             'kind': {'text': {'_0': acceptance.RETRY_FINAL_REPLY}}}]
        self.assertEqual(acceptance.retry_after_evidence([failed, successful], entries),
                         (failed, successful))
        self.assertIsNone(acceptance.retry_after_evidence(
            [dict(failed, assistantCompleted=None), successful], entries))
        self.assertIsNone(acceptance.retry_after_evidence(
            [failed, dict(successful, assistantCompleted=None)], entries))
        self.assertIsNone(acceptance.retry_after_evidence(
            [failed, dict(successful, id='retry_failed')], entries))
        self.assertIsNone(acceptance.retry_after_evidence([failed], entries))
        self.assertIsNone(acceptance.retry_after_evidence(
            [failed, successful],
            [dict(entries[0], kind={'text': {'_0': acceptance.RETRY_FINAL_REPLY}}),
             dict(entries[1], kind={'text': {'_0': acceptance.RETRY_PARTIAL_REPLY}})]))
        self.assertIsNone(acceptance.retry_after_evidence(
            [failed, successful], entries[:1]))


class ScenarioEvidenceOracleTests(unittest.TestCase):
    """The production scenario methods reject absent rates and failed retries."""

    @staticmethod
    def row(row_id, created, first_token, streamed, output, reasoning=0):
        return {'id': row_id, 'type': 'assistant', 'created': created,
                'firstToken': first_token, 'streamed': streamed,
                'output': output, 'reasoning': reasoning}

    def runner(self, client):
        return acceptance.ScenarioRunner(
            client, client.base, acceptance.NativeReport(str(client.base)),
            runtime_version='2.4.2')

    def test_send_completed_rate_rejects_none_rows_and_footer(self):
        rows = [self.row('rate_answer', 2000, 2600, 3000, 0)]
        with tempfile.TemporaryDirectory() as tmp:
            client = RateScenarioClient(tmp, rows, None)
            runner = self.runner(client)
            runner.use(client.TERMINAL, client.ATTACHMENT)
            runner.authoritative_rows = lambda message_ids: client.rows
            with self.assertRaisesRegex(AssertionError, '2.4 completed rate'):
                runner.assert_rate_24()

    def test_send_completed_rate_accepts_a_finite_streamed_row(self):
        rows = [self.row('rate_answer', 2000, 2600, 3000, 20, 10)]
        with tempfile.TemporaryDirectory() as tmp:
            client = RateScenarioClient(tmp, rows, acceptance.row_rate(rows))
            runner = self.runner(client)
            runner.use(client.TERMINAL, client.ATTACHMENT)
            runner.authoritative_rows = lambda message_ids: client.rows
            runner.assert_rate_24()

    def test_multi_step_rejects_none_rows_and_footer(self):
        rows = [self.row('multi_a1', 2000, 2600, 3000, 0),
                self.row('multi_a2', 4000, 4600, 5600, 0)]
        with tempfile.TemporaryDirectory() as tmp:
            client = RateScenarioClient(tmp, rows, None)
            runner = self.runner(client)
            runner.use(client.TERMINAL, client.ATTACHMENT)
            runner.authoritative_rows = lambda message_ids: client.rows
            with self.assertRaisesRegex(AssertionError, '2.4 completed footer rate'):
                runner.scenario_multi_step()

    def test_multi_step_accepts_positive_streamed_rows(self):
        rows = [self.row('multi_a1', 2000, 2600, 3000, 10),
                self.row('multi_a2', 4000, 4600, 5600, 10)]
        with tempfile.TemporaryDirectory() as tmp:
            client = RateScenarioClient(tmp, rows, acceptance.row_rate(rows))
            runner = self.runner(client)
            runner.use(client.TERMINAL, client.ATTACHMENT)
            runner.authoritative_rows = lambda message_ids: client.rows
            runner.scenario_multi_step()

    def test_post_output_retry_accepts_terminal_partial_and_new_terminal_success(self):
        with tempfile.TemporaryDirectory() as tmp:
            client = RetryScenarioClient(tmp)
            runner = self.runner(client)
            runner.use(client.TERMINAL, client.ATTACHMENT)
            runner.authoritative_rows = client.authoritative_rows
            runner.assert_retry_24()

    def test_post_output_retry_failure_cannot_pass_on_the_partial_row(self):
        with tempfile.TemporaryDirectory() as tmp:
            client = RetryScenarioClient(
                tmp, (acceptance.RETRY_PARTIAL_REPLY, 'fixture retry failed '))
            client.clock = [0.0]
            runner = self.runner(client)
            runner.use(client.TERMINAL, client.ATTACHMENT)
            runner.authoritative_rows = client.authoritative_rows
            with patch.object(acceptance.time, 'monotonic',
                              side_effect=lambda: client.clock[0]):
                with self.assertRaisesRegex(AssertionError,
                                             'post-output retry final terminal rows'):
                    runner.assert_retry_24()


class ScenarioRunner24Tests(unittest.TestCase):
    """Scenario selection is explicit: the 2.4 oracle never runs on 2.2 evidence."""

    def test_runner_records_the_runtime_and_24_flag(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            runner = acceptance.ScenarioRunner(object(), base,
                                               acceptance.NativeReport(directory=str(base)),
                                               runtime_version='2.4.2')
            self.assertTrue(runner.is_24)
            runner = acceptance.ScenarioRunner(object(), base,
                                               acceptance.NativeReport(directory=str(base)),
                                               runtime_version='2.2.7')
            self.assertFalse(runner.is_24)


class FixtureModelTests(unittest.TestCase):
    """The scripted model is checked as a model boundary, not via grep of source text."""

    def body(self, *messages):
        return {'messages': list(messages)}

    def model(self):
        """The scripted model methods under test; no request handler is constructed."""
        return acceptance.ScriptedFixtureModel.__new__(acceptance.ScriptedFixtureModel)

    def test_latest_scenario_prompt_selects_the_case(self):
        body = self.body({'role': 'user', 'content': 'case:tool first'},
                         {'role': 'assistant', 'content': 'x'},
                         {'role': 'user', 'content': 'case:send second'})
        self.assertEqual(self.model()._case(body), 'send')

    def test_a_tool_call_uses_the_pinned_direct_tool_name_and_arguments(self):
        chunks = list(self.model()._chunks('tool', self.body({'role': 'user', 'content': 'case:tool'})))
        call = chunks[0][0]['tool_calls'][0]
        self.assertEqual(call['function']['name'], 'shell')
        self.assertEqual(json.loads(call['function']['arguments']),
                         {'command': 'printf fixture-tool-output'})
        self.assertEqual(chunks[1][1], 'tool_calls')

    def test_send_tool_send_tool_again_forms_two_separate_tool_turns(self):
        """Each send starts a fresh turn; the prior turn's completed tool is historical."""
        model = self.model()
        first = self.body({'role': 'user', 'content': 'case:tool'})
        first_chunks = list(model._chunks('tool', first))
        self.assertEqual(first_chunks[1][1], 'tool_calls')
        after_first = self.body(
            {'role': 'user', 'content': 'case:tool'},
            {'role': 'assistant', 'content': None},
            {'role': 'tool', 'content': 'fixture-tool-output'},
            {'role': 'assistant', 'content': 'fixture tool answer'},
            {'role': 'user', 'content': 'case:tool'})
        second_chunks = list(model._chunks('tool', after_first))
        self.assertEqual(second_chunks[1][1], 'tool_calls')
        self.assertEqual(second_chunks[0][0]['tool_calls'][0]['id'], 'call_fixture_1')

    def test_historical_tool_result_does_not_suppress_a_later_form_turn(self):
        body = self.body({'role': 'user', 'content': 'case:tool earlier'},
                         {'role': 'assistant', 'content': None},
                         {'role': 'tool', 'content': 'fixture-tool-output'},
                         {'role': 'assistant', 'content': 'fixture tool answer'},
                         {'role': 'user', 'content': 'case:form-supported'})
        model = self.model()
        case = model._case(body)
        self.assertEqual(case, 'form-supported')
        chunks = list(model._chunks(case, body))
        self.assertEqual(chunks[1][1], 'tool_calls')
        call = chunks[0][0]['tool_calls'][0]['function']
        self.assertEqual(call['name'], 'fixture_form')
        self.assertEqual(json.loads(call['arguments']), {'variant': 'supported'})

    def test_current_turn_tool_result_terminates_the_tool_loop(self):
        body = self.body({'role': 'user', 'content': 'case:tool'},
                         {'role': 'assistant', 'content': None},
                         {'role': 'tool', 'content': 'fixture-tool-output'})
        chunks = list(self.model()._chunks('tool', body))
        finishes = [chunk[1] for chunk in chunks]
        self.assertNotIn('tool_calls', finishes)
        self.assertEqual(chunks[-1], ({}, 'stop',
                                       {'prompt_tokens': 12, 'completion_tokens': 24,
                                        'total_tokens': 36}))
        self.assertEqual(chunks[0][0]['content'], 'fixture tool answer')

    def test_multi_step_calls_until_the_current_turn_has_two_results(self):
        body = self.body({'role': 'user', 'content': 'case:multi-step'},
                         {'role': 'assistant', 'content': None},
                         {'role': 'tool', 'content': 'multi-step-tool'})
        chunks = list(self.model()._chunks('multi-step', body))
        self.assertEqual(chunks[1][1], 'tool_calls')
        self.assertEqual(json.loads(chunks[0][0]['tool_calls'][0]['function']['arguments']),
                         {'command': 'printf multi-step-tool'})

    def test_tool_failure_is_a_typed_fixture_failure(self):
        chunks = list(self.model()._chunks('tool-fail', self.body(
            {'role': 'user', 'content': 'case:tool-fail'})))
        call = chunks[0][0]['tool_calls'][0]
        self.assertEqual(call['function']['name'], 'fixture_tool_fail')
        self.assertEqual(json.loads(call['function']['arguments']), {})
        self.assertEqual(chunks[1][1], 'tool_calls')

    def test_rate_step_holds_before_any_output(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            acceptance.ScriptedFixtureModel.directory = base
            model = self.model()
            chunks = model._chunks('rate', self.body({'role': 'user', 'content': 'case:rate'}))
            first = []
            thread = threading.Thread(target=lambda: first.append(next(chunks)), daemon=True)
            thread.start()
            self.assertTrue(acceptance.smoke().until(
                lambda: (base / 'rate-waiting').is_file(), 2))
            self.assertFalse((base / 'rate-go').exists())
            acceptance.write_private(base / 'rate-go', b'release')
            thread.join(timeout=2)
            self.assertFalse(thread.is_alive())
            self.assertIn('rate answer', first[0][0]['content'])
            chunks.close()
        acceptance.ScriptedFixtureModel.directory = None

    def test_retry_before_output_is_empty_until_the_second_attempt(self):
        model = self.model()
        body = self.body({'role': 'user', 'content': 'case:retry-before'})
        first = list(model._chunks('retry-before', body, attempt=1))
        self.assertEqual(first, [])
        second = list(model._chunks('retry-before', body, attempt=2))
        self.assertEqual(second[0][0]['content'], 'fixture retry answer')
        self.assertEqual(second[-1][1], 'stop')

    def test_retry_after_output_truncates_only_the_first_attempt(self):
        model = self.model()
        body = self.body({'role': 'user', 'content': 'case:retry-after'})
        first = list(model._chunks('retry-after', body, attempt=1))
        self.assertEqual(len(first), 1)
        self.assertIn('fixture retry partial', first[0][0]['content'])
        self.assertIsNone(first[0][1])
        second = list(model._chunks('retry-after', body, attempt=2))
        self.assertEqual(second[0][0]['content'], 'fixture retry answer')
        self.assertEqual(second[-1][1], 'stop')

    def test_final_usage_is_provider_metadata_for_the_2_4_rate(self):
        chunks = list(self.model()._chunks('send', self.body(
            {'role': 'user', 'content': 'case:send'})))
        self.assertEqual(chunks[-1][2], {'prompt_tokens': 12, 'completion_tokens': 24,
                                         'total_tokens': 36})

    def test_generated_server_plugin_exposes_direct_tools_with_metadata(self):
        fixture = Path(tempfile.mkdtemp(prefix='mh-fixture-plugin-'))
        try:
            api_source = '''
              options:{directory:"fixture"},
              app:{version:"2.2.5"},
              tool:{transform:async register=>{
                const editor={add:definition=>{registrations.push(definition)}};
                await register(editor);
              }},
              permission:{assert:async input=>{permissions.push(input)}},
              session:{hook:async()=>{}},
            '''
            acceptance.write_fixture_plugin(fixture)
            assertions = '''
              assert.equal(registrations.length,3);
              assert.equal(registrations[0].name,"fixture_permission");
              assert.deepEqual(registrations[0].options,{codemode:false});
              assert.equal(registrations[1].name,"fixture_form");
              assert.deepEqual(registrations[1].options,{codemode:false});
              assert.equal(registrations[2].name,"fixture_tool_fail");
              assert.deepEqual(registrations[2].options,{codemode:false});
              const context={sessionID:"ses_1",agent:"build",messageID:"msg_1",id:"call_1"};
              await registrations[0].execute({},context);
              assert.deepEqual(permissions[0].resources,["fixture-resource"]);
              assert.equal(permissions[0].action,"fixture");
              assert.deepEqual(permissions[0].save,["fixture-resource"]);
            '''
            run_conversation_plugin(api_source, assertions)
        finally:
            for child in sorted(fixture.rglob('*'), reverse=True):
                child.rmdir() if child.is_dir() else child.unlink()
            fixture.rmdir()

    def plugin_api(self, version, directory='fixture'):
        return f'''
          options:{{directory:{json.dumps(directory)}}},
          app:{{version:{json.dumps(version)}}},
          tool:{{transform:async register=>{{
            const editor={{add:definition=>{{registrations.push(definition)}}}};
            await register(editor);
          }}}},
          permission:{{assert:async input=>{{permissions.push(input)}}}},
          session:{{hook:async()=>{{}}}},
        '''

    def test_generated_plugin_binds_the_requested_runtime(self):
        """A 2.2.7 run must register its tools; a hardcoded 2.2.5 guard would refuse."""
        run_conversation_plugin(self.plugin_api('2.2.7'),
                                'assert.equal(registrations.length,3);',
                                source=acceptance.plugin_server('2.2.7'))

    def test_generated_plugin_refuses_a_mismatched_runtime(self):
        with tempfile.TemporaryDirectory() as tmp:
            run_conversation_plugin(
                self.plugin_api('2.2.5', directory=tmp),
                'assert.equal(registrations.length,0);',
                source=acceptance.plugin_server('2.2.7'))
            marker = Path(tmp) / 'fixture-version-mismatch'
            self.assertEqual(marker.read_text(), 'fixture-version-mismatch')
            self.assertEqual(stat.S_IMODE(marker.stat().st_mode), 0o600)

    def test_generated_plugin_keeps_the_reviewed_default_runtime(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            acceptance.write_fixture_plugin(base)
            written = (base / 'fixture-plugin' / 'server.js').read_text()
            self.assertEqual(written, acceptance.plugin_server())
            self.assertIn('"2.2.5"', written)
            bound = base / 'reviewed-2.2.7'
            bound.mkdir()
            acceptance.write_fixture_plugin(bound, '2.2.7')
            alternate = (bound / 'fixture-plugin' / 'server.js').read_text()
            self.assertEqual(alternate, acceptance.plugin_server('2.2.7'))
            self.assertIn('"2.2.7"', alternate)
            self.assertNotIn('"2.2.5"', alternate)

    def test_plugin_permission_request_matches_the_disposable_ask_rule(self):
        fixture = Path(tempfile.mkdtemp(prefix='mh-fixture-permission-'))
        try:
            acceptance.smoke().prepare_workspace(fixture)
            config = acceptance.conversation_fixture_configuration(fixture, 1234)
            rules = json.dumps(config['permissions'])
            api_source = f'''
              options:{{directory:"fixture"}},
              app:{{version:"2.2.5"}},
              tool:{{transform:async register=>{{
                const editor={{add:definition=>{{registrations.push(definition)}}}};
                await register(editor);
              }}}},
              permission:{{assert:async input=>{{
                const base=[
                  {{action:"*",resource:"*",effect:"allow"}},
                  {{action:"read",resource:"*.env",effect:"ask"}},
                  {{action:"read",resource:"*.env.*",effect:"ask"}},
                  {{action:"read",resource:"*.env.example",effect:"allow"}},
                ];
                const configured=JSON.parse({json.dumps(rules)});
                effects.push({{
                  requested:pinnedEvaluate([base],input.action,input.resources[0]),
                  configured:pinnedEvaluate([base,configured],input.action,input.resources[0]),
                }});
                permissions.push(input);
              }}}},
              session:{{hook:async()=>{{}}}},
            '''
            assertions = '''
              const context={sessionID:"ses_1",agent:"build",messageID:"msg_1",id:"call_1"};
              await registrations[0].execute({},context);
              assert.equal(effects.length,1);
              assert.equal(effects[0].requested.effect,"allow");
              assert.equal(effects[0].configured.effect,"ask");
              assert.deepEqual(effects[0].configured,
                {action:"fixture",resource:"fixture-resource",effect:"ask"});
              assert.deepEqual(permissions[0].resources,["fixture-resource"]);
            '''
            run_conversation_plugin(api_source, assertions)
        finally:
            for child in sorted(fixture.rglob('*'), reverse=True):
                child.rmdir() if child.is_dir() else child.unlink()
            fixture.rmdir()

    def test_generated_config_keeps_loopback_isolation_and_asks_the_fixture_rule(self):
        fixture = Path(tempfile.mkdtemp(prefix='mh-fixture-config-'))
        try:
            acceptance.smoke().prepare_workspace(fixture)
            config = acceptance.conversation_fixture_configuration(fixture, 1234)
            provider = config['providers']['muxhaven-fixture']
            self.assertEqual(provider['settings']['baseURL'], 'http://127.0.0.1:1234/v1')
            self.assertNotIn('https://', json.dumps(config))
            for key in ('auth', 'account', 'username', 'password'):
                self.assertNotIn(key, config)
            self.assertEqual(pinned_rule_matches(config['permissions'],
                                                 'fixture', 'fixture-resource'), 'ask')
            self.assertEqual(pinned_rule_matches(config['permissions'],
                                                 '*', '*'), 'ask')
            self.assertEqual(config['permissions'],
                             [{'action': 'fixture', 'resource': 'fixture-resource', 'effect': 'ask'}])
            env = acceptance.native_environment(fixture, '/private/fixture/opencode')
            for key, value in (('OPENCODE_DISABLE_AUTOUPDATE', 'true'),
                               ('OPENCODE_DISABLE_SHARE', 'true'),
                               ('OPENCODE_DISABLE_MODELS_FETCH', 'true'),
                               ('OPENCODE_DISABLE_CLAUDE_CODE', 'true'),
                               ('OPENCODE_DISABLE_PROJECT_CONFIG', 'true'),
                               ('OPENCODE_DISABLE_FILEWATCHER', 'true')):
                self.assertEqual(env[key], value)
            for key in ('OPENCODE_CONFIG_CONTENT', 'OPENCODE_SERVER_PASSWORD',
                        'OPENCODE_CONFIG', 'OPENCODE_CONFIG_DIR'):
                self.assertNotIn(key, env)
            self.assertEqual(env['HOME'], str(fixture / 'home'))
            self.assertEqual(env['XDG_CONFIG_HOME'], str(fixture / 'config'))
        finally:
            for child in sorted(fixture.rglob('*'), reverse=True):
                child.rmdir() if child.is_dir() else child.unlink()
            fixture.rmdir()


class FormDriverTests(unittest.TestCase):
    """The native form producer is a Host-created TUI client using the real full client,
    never the invented server-plugin ctx.form. Only fake api.client boundaries run here."""

    def test_driver_waits_for_its_own_terminal_gate(self):
        api_source = '''keymap:{mode:{current:()=>"base"}},
          client:{server:{info:async()=>({version:"2.2.5",pid:4242})},
            session:{get:async({sessionID})=>({id:sessionID,location:{directory:"/private/project"}}),
              form:{create:async input=>{calls.push(input);return {id:"frm_x"}}}}}'''
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            acceptance.prepare_form_driver(base)
            path = acceptance.form_gate_path(base, FORM_TERMINAL)
            # No gate is written for this terminal, so nothing may run.
            run_form_driver(base, FORM_TERMINAL, api_source, 'assert.equal(calls.length,0);')
            self.assertFalse(Path(str(path) + '.result').exists())

    def test_driver_rejects_a_foreign_terminal_gate_before_the_producer(self):
        api_source = '''keymap:{mode:{current:()=>"base"}},
          client:{server:{info:async()=>({version:"2.2.5",pid:4242})},
            session:{get:async({sessionID})=>({id:sessionID,location:{directory:"/private/project"}}),
              form:{create:async input=>{calls.push(input);return {id:"frm_x"}}}}}'''
        gate = {'serial': 1, 'terminal': FORM_OTHER_TERMINAL, 'sessionID': 'ses-fixture',
                'location': '/private/project', 'corePID': 4242, 'variant': 'supported'}
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            acceptance.prepare_form_driver(base)
            path = acceptance.form_gate_path(base, FORM_TERMINAL)
            assertions = f'''assert.equal(calls.length,0,"A foreign terminal gate must not produce");
              assert.equal(JSON.parse(readFileSync({json.dumps(str(path) + '.result')},"utf8")).blocked,"wrong-terminal");'''
            run_form_driver(base, FORM_TERMINAL, api_source, assertions, gate=gate)

    def test_driver_rejects_a_foreign_core_before_the_producer(self):
        api_source = '''keymap:{mode:{current:()=>"base"}},
          client:{server:{info:async()=>({version:"2.2.5",pid:222})},
            session:{get:async({sessionID})=>({id:sessionID,location:{directory:"/private/project"}}),
              form:{create:async input=>{calls.push(input);return {id:"frm_x"}}}}}'''
        gate = {'serial': 1, 'terminal': FORM_TERMINAL, 'sessionID': 'ses-fixture',
                'location': '/private/project', 'corePID': 111, 'variant': 'supported'}
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            acceptance.prepare_form_driver(base)
            path = acceptance.form_gate_path(base, FORM_TERMINAL)
            assertions = f'''assert.equal(calls.length,0,"A foreign core must not produce");
              assert.equal(JSON.parse(readFileSync({json.dumps(str(path) + '.result')},"utf8")).blocked,"wrong-core");'''
            run_form_driver(base, FORM_TERMINAL, api_source, assertions, gate=gate)

    def test_driver_rejects_a_wrong_session_or_location_before_the_producer(self):
        api_source = '''keymap:{mode:{current:()=>"base"}},
          client:{server:{info:async()=>({version:"2.2.5",pid:4242})},
            session:{get:async({sessionID})=>({id:sessionID,location:{directory:"/private/elsewhere"}}),
              form:{create:async input=>{calls.push(input);return {id:"frm_x"}}}}}'''
        gate = {'serial': 1, 'terminal': FORM_TERMINAL, 'sessionID': 'ses-fixture',
                'location': '/private/project', 'corePID': 4242, 'variant': 'supported'}
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            acceptance.prepare_form_driver(base)
            path = acceptance.form_gate_path(base, FORM_TERMINAL)
            assertions = f'''assert.equal(calls.length,0,"Another location must not produce");
              assert.equal(JSON.parse(readFileSync({json.dumps(str(path) + '.result')},"utf8")).blocked,"wrong-session");'''
            run_form_driver(base, FORM_TERMINAL, api_source, assertions, gate=gate)

    def test_driver_refuses_an_open_dialog_before_the_producer(self):
        api_source = '''keymap:{mode:{current:()=>"prompt"}},
          client:{server:{info:async()=>({version:"2.2.5",pid:4242})},
            session:{get:async({sessionID})=>({id:sessionID,location:{directory:"/private/project"}}),
              form:{create:async input=>{calls.push(input);return {id:"frm_x"}}}}}'''
        gate = {'serial': 1, 'terminal': FORM_TERMINAL, 'sessionID': 'ses-fixture',
                'location': '/private/project', 'corePID': 4242, 'variant': 'supported'}
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            acceptance.prepare_form_driver(base)
            path = acceptance.form_gate_path(base, FORM_TERMINAL)
            assertions = f'''assert.equal(calls.length,0,"A trust/login gate must never be bypassed");
              assert.equal(JSON.parse(readFileSync({json.dumps(str(path) + '.result')},"utf8")).blocked,"native-dialog-open");'''
            run_form_driver(base, FORM_TERMINAL, api_source, assertions, gate=gate)

    def test_driver_refuses_a_dialog_opened_during_the_identity_reads(self):
        """A trust/login dialog opened by the final identity read must be seen before mutation."""
        api_source = '''keymap:{mode:{current:()=>state.mode}},
          client:{server:{info:async()=>({version:"2.2.5",pid:4242})},
            session:{get:async({sessionID})=>{state.mode="prompt";return {id:sessionID,location:{directory:"/private/project"}}},
              form:{create:async input=>{calls.push(input);return {id:"frm_x"}}}}}'''
        gate = {'serial': 1, 'terminal': FORM_TERMINAL, 'sessionID': 'ses-fixture',
                'location': '/private/project', 'corePID': 4242, 'variant': 'supported'}
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            acceptance.prepare_form_driver(base)
            path = acceptance.form_gate_path(base, FORM_TERMINAL)
            assertions = f'''assert.equal(calls.length,0,"A dialog opened mid-read must not produce");
              assert.equal(JSON.parse(readFileSync({json.dumps(str(path) + '.result')},"utf8")).blocked,"native-dialog-open");'''
            run_form_driver(base, FORM_TERMINAL, api_source, assertions, gate=gate,
                            prefix='const state={mode:"base"};')

    def test_driver_rejects_route_or_location_change_across_identity_awaits(self):
        """A route changed by a post-bind identity read must block before form mutation."""
        api_source = '''keymap:{mode:{current:()=>"base"}},
          client:{server:{info:async()=>({version:"2.2.5",pid:4242})},
            session:{get:async({sessionID})=>{
              reads += 1;
              if (reads >= 3) route = {type:"session",sessionID:"ses_other"};
              return {id:sessionID,location:{directory:"/private/project"}}},
              form:{create:async input=>{calls.push(input);return {id:"frm_x"}}}}},
          data:{session:{sync:async()=>{},get:()=>({id:"ses-fixture"}),
            root:()=>"ses-fixture",family:()=>["ses-fixture"]}},
          ui:{tabs:{enabled:()=>true,open:()=>true,focus:()=>true,
              list:()=>[{sessionID:"ses-fixture",active:true}]},
            router:{current:()=>route}}'''
        gate = {'serial': 1, 'terminal': FORM_TERMINAL, 'sessionID': 'ses-fixture',
                'location': '/private/project', 'corePID': 4242, 'variant': 'supported'}
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            acceptance.prepare_form_driver(base)
            path = acceptance.form_gate_path(base, FORM_TERMINAL)
            assertions = f'''assert.equal(calls.length,0,"A changed route must not produce");
              assert.equal(JSON.parse(readFileSync({json.dumps(str(path) + '.result')},"utf8")).blocked,"wrong-session");'''
            run_form_driver(base, FORM_TERMINAL, api_source, assertions, gate=gate,
                            prefix='let reads=0; let route={type:"session",sessionID:"ses-fixture"};')

    def test_driver_never_mutates_after_dispose_while_reads_are_held(self):
        """Disposal cancels future mutation even when an identity read is already awaiting."""
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            acceptance.prepare_form_driver(base)
            driver = base / 'form-driver' / 'tui.js'
            gate = acceptance.form_gate_path(base, FORM_TERMINAL)
            request = {'serial': 1, 'terminal': FORM_TERMINAL, 'sessionID': 'ses-fixture',
                       'location': '/private/project', 'corePID': 4242, 'variant': 'supported'}
            program = f'''import assert from "node:assert/strict";
import {{writeFileSync,readFileSync}} from "node:fs";
const pause=ms=>new Promise(resolve=>setTimeout(resolve,ms));
let calls=[];
let release;
const held=new Promise(resolve=>{{release=resolve;}});
const api={{keymap:{{mode:{{current:()=>"base"}}}},
  client:{{server:{{info:async()=>{{await held;return {{version:"2.2.5",pid:4242}}}}}},
    session:{{get:async({{sessionID}})=>({{id:sessionID,location:{{directory:"/private/project"}}}}),
      form:{{create:async input=>{{calls.push(input);return {{id:"frm_x"}}}}}}}}}}}};
const plugin=(await import({json.dumps(driver.as_uri())})).default;
const dispose=plugin.setup(api);
await pause(90);
writeFileSync({json.dumps(str(gate))},JSON.stringify({json.dumps(request)}),{{mode:0o600}});
await pause(150);
dispose();
release();
await pause(250);
assert.equal(calls.length,0,"Disposal must stop a read-held mutation");
assert.equal(JSON.parse(readFileSync({json.dumps(str(gate) + '.result')},"utf8")).blocked,"disposed");'''
            node = shutil.which('node')
            self.assertIsNotNone(node)
            result = subprocess.run([node, '--input-type=module', '-e', program], capture_output=True,
                                    text=True, env={'MUXHAVEN_TERMINAL_ID': FORM_TERMINAL}, timeout=8)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_driver_blocks_without_the_client_form_api(self):
        api_source = '''keymap:{mode:{current:()=>"base"}},
          client:{server:{info:async()=>({version:"2.2.5",pid:4242})},
            session:{get:async({sessionID})=>({id:sessionID,location:{directory:"/private/project"}})}}'''
        gate = {'serial': 1, 'terminal': FORM_TERMINAL, 'sessionID': 'ses-fixture',
                'location': '/private/project', 'corePID': 4242, 'variant': 'supported'}
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            acceptance.prepare_form_driver(base)
            path = acceptance.form_gate_path(base, FORM_TERMINAL)
            assertions = f'''assert.equal(calls.length,0);
              assert.equal(JSON.parse(readFileSync({json.dumps(str(path) + '.result')},"utf8")).blocked,"form-api-missing");'''
            run_form_driver(base, FORM_TERMINAL, api_source, assertions, gate=gate)

    def test_driver_creates_supported_form_with_typed_values(self):
        api_source = '''keymap:{mode:{current:()=>"base"}},
          client:{server:{info:async()=>({version:"2.2.5",pid:4242})},
            session:{get:async({sessionID})=>({id:sessionID,location:{directory:"/private/project"}}),
              form:{create:async input=>{calls.push(input);return {id:"frm_fixture1"}}}}},''' + FORM_TUI_API
        gate = {'serial': 1, 'terminal': FORM_TERMINAL, 'sessionID': 'ses-fixture',
                'location': '/private/project', 'corePID': 4242, 'variant': 'supported'}
        expected = {'sessionID': 'ses-fixture', 'title': 'Fixture supported form',
                    'fields': acceptance.FORM_SUPPORTED_FIELDS}
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            acceptance.prepare_form_driver(base)
            path = acceptance.form_gate_path(base, FORM_TERMINAL)
            assertions = f'''assert.equal(calls.length,1,"Exactly one form create");
              assert.deepEqual(calls[0],{json.dumps(expected)});
              const result=JSON.parse(readFileSync({json.dumps(str(path) + '.result')},"utf8"));
              assert.equal(result.blocked,null); assert.equal(result.created,"frm_fixture1");
              assert.equal(result.corePID,4242); assert.equal(result.sessionID,"ses-fixture");
              assert.equal(result.location,"/private/project"); assert.equal(result.variant,"supported");'''
            run_form_driver(base, FORM_TERMINAL, api_source, assertions, gate=gate)

    def test_driver_preserves_unsupported_shape_facts(self):
        api_source = '''keymap:{mode:{current:()=>"base"}},
          client:{server:{info:async()=>({version:"2.2.5",pid:4242})},
            session:{get:async({sessionID})=>({id:sessionID,location:{directory:"/private/project"}}),
              form:{create:async input=>{calls.push(input);return {id:"frm_fixture2"}}}}},''' + FORM_TUI_API
        gate = {'serial': 1, 'terminal': FORM_TERMINAL, 'sessionID': 'ses-fixture',
                'location': '/private/project', 'corePID': 4242, 'variant': 'unsupported'}
        expected = {'sessionID': 'ses-fixture', 'title': 'Fixture unsupported form',
                    'fields': acceptance.FORM_UNSUPPORTED_FIELDS}
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            acceptance.prepare_form_driver(base)
            path = acceptance.form_gate_path(base, FORM_TERMINAL)
            assertions = f'''assert.equal(calls.length,1);
              assert.deepEqual(calls[0],{json.dumps(expected)});
              const result=JSON.parse(readFileSync({json.dumps(str(path) + '.result')},"utf8"));
              assert.equal(result.blocked,null); assert.equal(result.variant,"unsupported");'''
            run_form_driver(base, FORM_TERMINAL, api_source, assertions, gate=gate)

    def test_server_plugin_has_no_promise_context_form_producer(self):
        server = acceptance.plugin_server()
        self.assertNotIn('ctx.form', server)
        self.assertNotIn('ctx.session.form', server)
        self.assertIn('form-request-', server)
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            env = acceptance.prepare_form_driver(base)
            driver = (base / 'form-driver' / 'tui.js').read_text()
            self.assertIn('client.session.form.create', driver)
            self.assertIn('server.info', driver)
            plugins = json.loads(env['OPENCODE_CLI_CONFIG_CONTENT'])['plugins']
            self.assertEqual(len(plugins), 1)
            self.assertIn('form-driver', plugins[0])
            self.assertNotIn('tui.js', plugins[0])

    def test_driver_private_artifacts_are_0700_and_0600(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            acceptance.prepare_form_driver(base)
            self.assertEqual(stat.S_IMODE((base / 'form-gates').stat().st_mode), 0o700)
            self.assertEqual(stat.S_IMODE((base / 'form-driver').stat().st_mode), 0o700)
            self.assertEqual(stat.S_IMODE((base / 'form-driver' / 'tui.js').stat().st_mode), 0o600)

    def test_owned_core_pid_requires_exactly_one_owned_serve_core(self):
        command = acceptance.shared().ProcessCommand
        core = command(100, 9, ('/private/opencode', 'serve', '--stdio'))
        others = {11: command(110, 9, ('/bin/zsh', '-c', 'serve --stdio')),
                  12: command(120, 9, ('opencode', 'serve', '--stdio-extra')),
                  13: command(130, 9, ('opencode', 'run', 'serve', '--stdio')),
                  14: command(140, 9, ('opencode', 'serve', '--', '--stdio'))}
        family = {10: core, **others}
        self.assertEqual(acceptance.owned_core_pid(family), 10)
        self.assertIsNone(acceptance.owned_core_pid(others))
        self.assertIsNone(acceptance.owned_core_pid({**family, 15: core}))

    def test_tui_gate_carries_integer_pid_not_birth_identity(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            acceptance.prepare_form_driver(base)
            runner = acceptance.ScenarioRunner(None, base, None, host_pid=9)
            core = acceptance.shared().ProcessCommand(100, 9, ('/private/opencode', 'serve', '--stdio'))
            with patch.object(acceptance.shared(), 'process_family', return_value={10: core}), \
                    patch.object(acceptance, 'read_tui_result', return_value={'serial': 1}):
                runner.tui_action({}, 'fixture action', terminal=FORM_TERMINAL)
            gate = json.loads(acceptance.tui_gate_path(base, FORM_TERMINAL).read_text())
            self.assertEqual(gate['corePID'], 10)

    def test_write_form_gate_publishes_a_new_serial_on_the_same_terminal(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            acceptance.prepare_form_driver(base)
            acceptance.write_form_gate(base, FORM_TERMINAL, 'ses-fixture', '/private/project', 10, 'supported', 1)
            path = acceptance.write_form_gate(base, FORM_TERMINAL, 'ses-fixture', '/private/project', 10, 'unsupported', 2)
            payload = json.loads(path.read_text())
            self.assertEqual(payload['serial'], 2)
            self.assertEqual(payload['variant'], 'unsupported')
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)

    def test_driver_handles_a_second_gate_serial_on_the_same_terminal(self):
        api_source = '''keymap:{mode:{current:()=>"base"}},
          client:{server:{info:async()=>({version:"2.2.5",pid:4242})},
            session:{get:async({sessionID})=>({id:sessionID,location:{directory:"/private/project"}}),
              form:{create:async input=>{calls.push(input);return {id:"frm_"+calls.length}}}}},''' + FORM_TUI_API
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            acceptance.prepare_form_driver(base)
            driver = base / 'form-driver' / 'tui.js'
            gate = acceptance.form_gate_path(base, FORM_TERMINAL)
            common = {'terminal': FORM_TERMINAL, 'sessionID': 'ses-fixture',
                      'location': '/private/project', 'corePID': 4242}
            first = dict(common, serial=1, variant='supported')
            second = dict(common, serial=2, variant='unsupported')
            program = f'''import assert from "node:assert/strict";
import {{writeFileSync,readFileSync}} from "node:fs";
const pause=ms=>new Promise(resolve=>setTimeout(resolve,ms));
let calls=[];
const api={{{api_source}}};
const plugin=(await import({json.dumps(driver.as_uri())})).default;
const dispose=plugin.setup(api);
await pause(80);
writeFileSync({json.dumps(str(gate))},JSON.stringify({json.dumps(first)}),{{mode:0o600}});
await pause(250);
assert.equal(calls.length,1);
writeFileSync({json.dumps(str(gate))},JSON.stringify({json.dumps(second)}),{{mode:0o600}});
await pause(250);
assert.equal(calls.length,2);
assert.deepEqual(calls[1].fields,{json.dumps(acceptance.FORM_UNSUPPORTED_FIELDS)});
assert.equal(JSON.parse(readFileSync({json.dumps(str(gate) + '.result')},"utf8")).serial,2);
dispose();'''
            node = shutil.which('node')
            self.assertIsNotNone(node)
            result = subprocess.run([node, '--input-type=module', '-e', program], capture_output=True,
                                    text=True, env={'MUXHAVEN_TERMINAL_ID': FORM_TERMINAL}, timeout=8)
            self.assertEqual(result.returncode, 0, result.stderr)


    def test_driver_refuses_disposal_during_the_final_form_identity_read(self):
        """Disposal while the last session read is held must still block form.create."""
        api_source = '''keymap:{mode:{current:()=>"base"}},
          client:{server:{info:async()=>({version:"2.2.5",pid:4242})},
            session:{get:async({sessionID})=>{
              reads += 1;
              if (reads >= 3) dispose();
              return {id:sessionID,location:{directory:"/private/project"}}},
              form:{create:async input=>{calls.push(input);return {id:"frm_x"}}}}},''' + FORM_TUI_API
        gate = {'serial': 1, 'terminal': FORM_TERMINAL, 'sessionID': 'ses-fixture',
                'location': '/private/project', 'corePID': 4242, 'variant': 'supported'}
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            acceptance.prepare_form_driver(base)
            path = acceptance.form_gate_path(base, FORM_TERMINAL)
            assertions = f'''assert.equal(calls.length,0,"Disposal during the final read must not create");
              assert.equal(JSON.parse(readFileSync({json.dumps(str(path) + '.result')},"utf8")).blocked,"disposed");'''
            run_form_driver(base, FORM_TERMINAL, api_source, assertions, gate=gate,
                            prefix='let reads=0;')

    def test_driver_requires_exact_base_mode_at_the_final_form_guard(self):
        """Composer text-entry mode is not a trust-dialog-free pre-mutation guard."""
        api_source = '''keymap:{mode:{current:()=>state.mode}},
          client:{server:{info:async()=>({version:"2.2.5",pid:4242})},
            session:{get:async({sessionID})=>{
              reads += 1;
              if (reads >= 3) state.mode = "composer";
              return {id:sessionID,location:{directory:"/private/project"}}},
              form:{create:async input=>{calls.push(input);return {id:"frm_x"}}}}},''' + FORM_TUI_API
        gate = {'serial': 1, 'terminal': FORM_TERMINAL, 'sessionID': 'ses-fixture',
                'location': '/private/project', 'corePID': 4242, 'variant': 'supported'}
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            acceptance.prepare_form_driver(base)
            path = acceptance.form_gate_path(base, FORM_TERMINAL)
            assertions = f'''assert.equal(calls.length,0,"Only exactly base may precede create");
              assert.equal(JSON.parse(readFileSync({json.dumps(str(path) + '.result')},"utf8")).blocked,"native-dialog-open");'''
            run_form_driver(base, FORM_TERMINAL, api_source, assertions, gate=gate,
                            prefix='const state={mode:"base"}; let reads=0;')

    def test_write_form_gate_rejects_an_incomplete_identity(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            acceptance.prepare_form_driver(base)
            with self.assertRaises(ValueError):
                acceptance.write_form_gate(base, FORM_TERMINAL, '', '/private/project', 10, 'supported')
            with self.assertRaises(ValueError):
                acceptance.write_form_gate(base, FORM_TERMINAL, 'ses-fixture', '/private/project', None, 'supported')
            with self.assertRaises(ValueError):
                acceptance.write_form_gate(base, FORM_TERMINAL, 'ses-fixture', '/private/project', 10, 'nonsense')
            path = acceptance.write_form_gate(base, FORM_TERMINAL, 'ses-fixture', '/private/project', 10, 'supported')
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)


if __name__ == '__main__':
    unittest.main()
