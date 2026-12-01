#!/usr/bin/env python3
"""Allowlist gate for the native OpenCode conversation. Fetches nothing and reads no user config.

Static checks compare caller-supplied pinned files with the committed subset and event manifest.
The native gate runs only explicit binaries and inputs, under a disposable 0700 directory, and
reports every scenario separately. The exact runtime release and the reviewed source-evidence
release are independent inputs: an explicit 2.4.1 runtime may be checked against committed
2.4.2 source evidence, and the report names both. --source-version only selects from the
committed reviewed pin allowlist; arbitrary evidence JSON is not a CLI input. Static or fixture
success never authorizes an allowlist change: the Swift decoder/projection suites and
real-provider acceptance remain separate results.
"""
import argparse
import base64
from dataclasses import dataclass, field
import hashlib
import http.server
import importlib.util
import json
import math
import os
from pathlib import Path
import re
import select
import shlex
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import uuid

HERE = Path(__file__).resolve().parent
SUBSET = HERE / 'conversation-openapi-subset.json'
EVIDENCE = HERE / 'conversation-event-evidence.json'
# Reviewed source-evidence allowlist. Only these committed files may satisfy
# --source-version: a caller cannot nominate arbitrary JSON as reviewed evidence.
# A version absent here is unreviewed; a listed file that is missing fails closed.
EVIDENCE_PINS = {
    '2.2.5': EVIDENCE,
    '2.2.7': HERE / 'conversation-event-evidence-2.2.7.json',
    '2.4.0': HERE / 'conversation-event-evidence-2.4.0.json',
    '2.4.1': HERE / 'conversation-event-evidence-2.4.1.json',
    '2.4.2': HERE / 'conversation-event-evidence-2.4.2.json',
}
DEFAULT_SOURCE_VERSION = '2.2.5'
# The closed official release matrix. The Host admits a verified minor line, but this
# gate runs only the releases whose exact binaries and source pins were reviewed.
# 2.3.x is deliberately absent: its trial never covered this native conversation.
RUNTIME_VERSIONS = ('2.2.5', '2.2.7', '2.4.0', '2.4.1', '2.4.2')
HTTP_METHODS = ('get', 'post', 'put', 'patch', 'delete')
REVIEW_REQUIRED = 'event source review required'
# Default remains the reviewed 2.2.5 pin. A per-invocation source version selects
# only from EVIDENCE_PINS; an unreviewed or missing pin is a closed failure, never
# a silent fallback to another minor's source hashes.
NATIVE_VERSION = '2.2.5'
# Conversation attach itself requires the launch policy that first admitted the
# native conversation. A 2.4 runtime additionally needs revision 7, which admits
# the stable 2.4 line through the verified-minor policy, even though the
# conversation attachment revision stayed at 1.
CONVERSATION_MINIMUM_LAUNCH_REVISION = 5


def required_launch_revision(runtime_version):
    """Host launch policy revision for one of the five reviewed runtimes.

    Revision 5 keeps the historical 2.2.5 admission, revision 6 freezes the
    exact 2.2.5/2.2.7 pair, and revision 7 admits the verified stable 2.4 line.
    A 2.3.x trial or any unreviewed release is refused rather than mapped onto
    a neighboring policy.
    """
    if runtime_version not in RUNTIME_VERSIONS:
        raise ValueError('unreviewed runtime version')
    if runtime_version == '2.2.5':
        return 5
    return 6 if runtime_version == '2.2.7' else 7


def hello_supports_conversation(hello, runtime_version=NATIVE_VERSION):
    """True only for the conversation revision and matching launch policy."""
    try:
        launch_revision = required_launch_revision(runtime_version)
    except ValueError:
        return False
    required = max(CONVERSATION_MINIMUM_LAUNCH_REVISION, launch_revision)
    return ((hello.get('openCodeLaunchRevision') or 0) >= required
            and hello.get('openCodeConversationRevision') == 1)


def resolve_event_evidence(source_version=None):
    """Return the committed reviewed evidence path for an explicit source version.

    Only the allowlist chooses a pin. No path, glob or nearby filename can supply
    arbitrary JSON, and an unreviewed version or missing committed file fails closed.
    """
    version = DEFAULT_SOURCE_VERSION if source_version is None else source_version
    pin = EVIDENCE_PINS.get(version)
    if pin is None:
        raise ValueError(f'unreviewed source version: {version}')
    if not pin.is_file():
        raise FileNotFoundError(f'reviewed event evidence missing for {version}: {pin.name}')
    return version, pin
FRAME_LIMIT = 64 * 1024 * 1024
QUEUED_UPDATE_LIMIT = 1024
QUEUED_UPDATE_BYTES = 32 * 1024 * 1024
SMOKE = None
SHARED = None


def _sibling(name, filename):
    """Load a sibling helper lazily; importing this module starts no process."""
    spec = importlib.util.spec_from_file_location(name, HERE / filename)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def smoke():
    global SMOKE
    if SMOKE is None:
        SMOKE = _sibling('conversation_real_smoke', 'real-smoke.py')
    return SMOKE


def shared():
    global SHARED
    if SHARED is None:
        SHARED = _sibling('conversation_shared_services', 'shared-services.py')
    return SHARED


# --- Static HTTP and event-source checks -------------------------------------------------------

def endpoint_key(method, path):
    parts = ['{}' if part.startswith('{') else part for part in path.split('/')]
    return f'{method.upper()} {"/".join(parts)}'


def signature(schema):
    """A stable type description; a nested object contributes its own required fields."""
    if not isinstance(schema, dict):
        return 'unknown'
    if '$ref' in schema:
        return schema['$ref'].rsplit('/', 1)[-1]
    for union in ('anyOf', 'oneOf', 'allOf'):
        if union in schema:
            return {union: sorted(json.dumps(signature(item), sort_keys=True) for item in schema[union])}
    kind = schema.get('type', 'unknown')
    if kind == 'array':
        return {'array': signature(schema.get('items'))}
    if kind == 'object':
        if schema.get('properties'):
            return shape(schema)
        return map_signature(schema)
    return kind


def map_signature(schema):
    """Preserve the value schema and openness of an object map.

    JSON Schema defaults an absent additionalProperties to true, so only an explicit boolean is
    stored; a pattern-only map gets the explicit open default rather than being mistaken for closed.
    """
    mapped = {}
    patterns = schema.get('patternProperties')
    if isinstance(patterns, dict):
        mapped['pattern'] = {pattern: signature(value) for pattern, value in sorted(patterns.items())}
    additional = schema.get('additionalProperties')
    if isinstance(additional, bool):
        mapped['additional'] = additional
    elif isinstance(additional, dict):
        mapped['additional'] = signature(additional)
    elif patterns:
        mapped['additional'] = True
    return {'map': mapped} if mapped else 'object'


def shape(schema):
    if not isinstance(schema, dict) or 'properties' not in schema:
        return {'type': signature(schema)}
    properties = schema['properties']
    return {'required': {name: signature(properties.get(name)) for name in sorted(schema.get('required', []))}}


def references(value, found):
    if isinstance(value, dict):
        reference = value.get('$ref')
        if isinstance(reference, str):
            found.add(reference.rsplit('/', 1)[-1])
        for item in value.values():
            references(item, found)
    elif isinstance(value, list):
        for item in value:
            references(item, found)
    return found


def operations(document):
    result = {}
    for path, item in document.get('paths', {}).items():
        for method in HTTP_METHODS:
            if method in item:
                result[endpoint_key(method, path)] = item[method]
    return result


def operation_schemas(operation):
    """Returns the request body and success response schemas the transport depends on."""
    result = {}
    body = operation.get('requestBody', {}).get('content', {}).get('application/json', {}).get('schema')
    if body is not None:
        result['request'] = body
    for status, response in operation.get('responses', {}).items():
        schema = response.get('content', {}).get('application/json', {}).get('schema')
        if status.startswith('2') and schema is not None:
            result['response'] = schema
    return result


def build_subset(document, endpoints):
    available = operations(document)
    schemas = document.get('components', {}).get('schemas', {})
    subset = {'endpoints': {}, 'schemas': {}}
    pending = set()
    for key in endpoints:
        if key not in available:
            raise ValueError(f'unknown endpoint {key}')
        parts = operation_schemas(available[key])
        subset['endpoints'][key] = {name: signature(schema) for name, schema in parts.items()}
        references(parts, pending)
    while pending:
        name = pending.pop()
        if name in subset['schemas'] or name not in schemas:
            continue
        subset['schemas'][name] = shape(schemas[name]) if 'properties' in schemas[name] else signature(schemas[name])
        references(schemas[name], pending)
    return subset


def contains(expected, actual):
    """A required field may gain neighbours; removing or retyping one fails."""
    if isinstance(expected, dict) and isinstance(actual, dict):
        if 'map' in expected or 'map' in actual:
            if 'map' not in expected or 'map' not in actual:
                return False
            return contains_map(expected['map'], actual['map'])
        if 'required' in expected and 'required' in actual:
            return all(name in actual['required'] and contains(kind, actual['required'][name])
                       for name, kind in expected['required'].items())
    return expected == actual


def contains_map(expected, actual):
    if not isinstance(expected, dict) or not isinstance(actual, dict):
        return False
    patterns = expected.get('pattern')
    current = actual.get('pattern', {})
    if not isinstance(current, dict):
        return False
    if patterns is not None:
        if not isinstance(patterns, dict):
            return False
        for pattern, kind in patterns.items():
            if pattern not in current or not contains(kind, current[pattern]):
                return False
    domains = list(patterns.values()) if isinstance(patterns, dict) else []
    additional = expected.get('additional')
    if additional is not None and not isinstance(additional, bool):
        domains.append(additional)
    for pattern, kind in current.items():
        if isinstance(patterns, dict) and pattern in patterns:
            continue
        if expected.get('additional') is True:
            continue
        if not domains or not any(contains(domain, kind) for domain in domains):
            return False
    if 'additional' in expected:
        additional = actual.get('additional', True)
        if additional != expected['additional']:
            if isinstance(expected['additional'], dict) and isinstance(additional, dict):
                if not contains(expected['additional'], additional):
                    return False
            else:
                return False
    return True


def check_http(document, subset):
    failures = []
    available = operations(document)
    schemas = document.get('components', {}).get('schemas', {})
    for key, expected in subset['endpoints'].items():
        if key not in available:
            failures.append(f'missing endpoint {key}')
            continue
        current = {name: signature(schema) for name, schema in operation_schemas(available[key]).items()}
        for part, kind in expected.items():
            if part not in current or not contains(kind, current[part]):
                failures.append(f'changed {part} of {key}')
    for name, expected in subset['schemas'].items():
        if name not in schemas:
            failures.append(f'missing schema {name}')
            continue
        current = shape(schemas[name]) if 'properties' in schemas[name] else signature(schemas[name])
        if contains(expected, current):
            continue
        required = current.get('required', {}) if isinstance(current, dict) else {}
        fields = expected.get('required', {}) if isinstance(expected, dict) else {}
        changed = [field for field, kind in fields.items() if field not in required or not contains(kind, required[field])]
        failures.append(f'changed schema {name}: {", ".join(changed) or "type"}')
    return failures


def check_event_sources(root, evidence):
    failures = []
    for relative, expected in evidence['sources'].items():
        try:
            actual = hashlib.sha256((Path(root) / relative).read_bytes()).hexdigest()
        except OSError:
            failures.append(f'{REVIEW_REQUIRED}: {relative} missing')
            continue
        if actual != expected:
            failures.append(f'{REVIEW_REQUIRED}: {relative} changed')
    return failures


def check_event_pin(evidence):
    """Validate the reviewed-pin manifest itself before using its hashes.

    An ambiguous pin may not choose which minor it belongs to. The invocation
    supplies that identity, and the manifest must agree with it.
    """
    if not isinstance(evidence, dict):
        return ['event evidence is not an object']
    version = evidence.get('version')
    commit = evidence.get('commit')
    sources = evidence.get('sources')
    if not isinstance(version, str) or re.fullmatch(r'2\.[234]\.[0-9]+', version) is None:
        return ['event evidence has no exact stable version']
    if not isinstance(commit, str) or re.fullmatch(r'[0-9a-f]{40}', commit) is None:
        return ['event evidence has no reviewed commit']
    if not isinstance(sources, dict) or not sources:
        return ['event evidence has no reviewed source pin']
    return []


def check_event_pin_version(evidence, source_version):
    """The declared source pin must match the explicitly selected source version."""
    version = evidence.get('version') if isinstance(evidence, dict) else None
    if version != source_version:
        return [f'event evidence version {version!r} does not match {source_version!r}']
    return []


def run_static(openapi, event_root, out=sys.stdout, *, source_version=None):
    subset = json.loads(SUBSET.read_text())
    failures = check_http(json.loads(Path(openapi).read_text()), subset)
    for failure in failures:
        print(f'HTTP structure failed: {failure}', file=out)
    if not failures:
        print('HTTP structure passed' + ('' if event_root else '; event compatibility not checked'), file=out)
    if event_root is None:
        if source_version is not None:
            print('Event sources failed: a source version requires --event-source-root', file=out)
            return 1
        return 1 if failures else 0
    try:
        source_version, event_evidence = resolve_event_evidence(source_version)
        evidence = json.loads(event_evidence.read_text())
    except (OSError, ValueError, json.JSONDecodeError) as error:
        print(f'Event sources failed: {error}', file=out)
        return 1
    event_failures = check_event_pin(evidence) + check_event_pin_version(evidence, source_version)
    event_failures.extend(check_event_sources(event_root, evidence))
    for failure in event_failures:
        print(f'Event sources failed: {failure}', file=out)
    if not event_failures:
        print(f'Event sources passed for {source_version}; run the Swift event fixture suites separately', file=out)
    return 1 if failures or event_failures else 0


# --- Wire value helpers ------------------------------------------------------------------------
#
# Task 10 owns the Host RPC. These helpers are the one place that names its approved opcodes and
# Swift Codable spellings, so a wire correction stays local. `HostRequest.id` is the operation
# identity. An enum case with an unnamed associated value encodes its payload under `_0`;
# named associated values keep their labels. TerminalSessionID is `{rawValue: UUID}`.

class WireError(Exception):
    """A Host wire/decoder fault.

    `operation`, `phase` and `category` are fixed code tokens for scenario reporting.
    The exception message may carry unverified Host text, so it is never reported.
    """

    def __init__(self, message, operation=None, phase=None, category=None):
        super().__init__(message)
        self.operation = operation
        self.phase = phase
        self.category = category

    def contextual(self, operation, phase, category=None):
        if self.operation is None:
            self.operation = operation
        if self.phase is None:
            self.phase = phase
        if self.category is None:
            self.category = category
        return self

    def sanitized(self):
        fields = ' '.join(f'{name}={value}' for name, value in (
            ('operation', self.operation), ('phase', self.phase),
            ('category', self.category)) if value)
        return f'WireError {fields}' if fields else 'WireError'


def failure_detail(error):
    """A generic scenario failure names its type; a wire fault adds fixed safe context."""
    return error.sanitized() if isinstance(error, WireError) else type(error).__name__


class Blocked(Exception):
    """A missing native capability or producer, never a waived or simulated pass."""

    def __init__(self, message, extra=None):
        super().__init__(message)
        self.extra = extra or {}

    @classmethod
    def with_scenario(cls, message, name):
        return cls(message, {'scenario': name})


def enum_case(name, payload=None):
    return {name: {} if payload is None else payload}


def terminal_identifier(raw):
    """TerminalSessionID is a Codable wrapper around the UUID raw value."""
    raw = raw_value(raw)
    return {'rawValue': str(raw).upper()}


def harness_identifier(raw):
    return {'rawValue': raw_value(raw)}


def canonical_uuid(value, what):
    """A wire UUID is a canonical uppercase string; never accept a foreign spelling."""
    if not isinstance(value, str):
        raise ValueError(f'{what} is not a UUID string')
    try:
        parsed = uuid.UUID(value)
    except ValueError:
        raise ValueError(f'{what} is not a UUID') from None
    if str(parsed).upper() != value:
        raise ValueError(f'{what} is not a canonical UUID')
    return value


def send_action(text, files=(), request_id=None):
    encoded = []
    for item in files:
        encoded.append({key: value for key, value in dict(item).items() if value is not None})
    return {'send': {'text': text, 'files': encoded,
                     'requestID': str(request_id or uuid.uuid4()).upper()}}


def reply_permission_action(request_id, decision='once', message=None):
    payload = {'id': request_id, 'decision': decision}
    if message is not None:
        payload['message'] = message
    return {'replyPermission': payload}


def form_value(value):
    """OpenCodeFormValue tags carry an unnamed `_0` payload, never a flat guess."""
    if isinstance(value, dict):
        if len(value) != 1:
            raise ValueError('form value must carry exactly one tag')
        kind, payload = next(iter(value.items()))
        if kind not in ('text', 'choices', 'bool'):
            raise ValueError(f'unknown form value kind {kind}')
        if isinstance(payload, dict) and set(payload) == {'_0'}:
            return value
        content = payload.get('_0') if isinstance(payload, dict) else payload
        return form_value((kind, content))
    kind, content = value
    if kind == 'text':
        return {'text': {'_0': str(content)}}
    if kind == 'choices':
        return {'choices': {'_0': [str(item) for item in content]}}
    if kind == 'bool':
        return {'bool': {'_0': bool(content)}}
    raise ValueError(f'unknown form value kind {kind}')


def reply_form_action(form_id, values):
    return {'replyForm': {'id': form_id,
                          'values': {key: form_value(value) for key, value in values.items()}}}


def cancel_form_action(form_id):
    return {'cancelForm': {'id': form_id}}


def revert_action(message_id):
    return {'revert': {'messageID': message_id}}


def fork_action(before=None):
    return {'fork': {} if before is None else {'before': before}}


def show_session_action(session_id):
    return {'showSession': {} if session_id is None else {'_0': harness_identifier(session_id)}}


def conversation_request(directory, configuration):
    return {'workingDirectory': str(directory), 'configuration': configuration}


def conversation_attachment_arguments(terminal, revision=1):
    return {'_0': terminal_identifier(terminal), '_1': revision}


def conversation_action_arguments(terminal, attachment, sequence, action):
    return {'_0': terminal_identifier(terminal), '_1': attachment, '_2': sequence, '_3': action}


def conversation_detail_arguments(terminal, session, message_id, tool_id):
    return {'_0': terminal_identifier(terminal), '_1': harness_identifier(session),
            '_2': message_id, '_3': tool_id}


def conversation_older_arguments(terminal, session):
    return {'_0': terminal_identifier(terminal), '_1': harness_identifier(session)}


def conversation_files_arguments(terminal, query):
    return {'_0': terminal_identifier(terminal), '_1': query}


def switch_surface_arguments(terminal, target, attachment, draft=None):
    """The tuple UUID is the current owning attachment; HostRequest.id is the operation ID."""
    arguments = {'_0': terminal_identifier(terminal), '_1': target, '_2': attachment}
    if draft is not None:
        arguments['_3'] = draft
    return arguments


def select_tab_arguments(terminal, attachment, bridge_id, layout_generation, session_id):
    """The five unnamed fields of HostRequest .openCodeTabOperation for one root select."""
    if isinstance(layout_generation, bool) or not isinstance(layout_generation, int) or layout_generation < 0:
        raise ValueError('tab select layout generation is not an unsigned integer')
    session = raw_harness(session_id)
    if not isinstance(session, str) or not session:
        raise ValueError('tab select has no target session identity')
    return {'_0': terminal_identifier(terminal),
            '_1': canonical_uuid(attachment, 'tab select attachment'),
            '_2': canonical_uuid(bridge_id, 'tab select bridge'),
            '_3': layout_generation,
            '_4': {'type': 'select', 'sessionID': session}}


def host_request(operation, arguments=None, *, generation=None, identity=None):
    """The framed HostRequest envelope. `id` is the caller's operation identity."""
    identity = str(identity or uuid.uuid4())
    if not identity:
        raise ValueError('a Host request needs an identity')
    request = {'id': identity, 'issuedAt': time.time() - 978307200,
               'operation': {operation: arguments if arguments is not None else {}}}
    if generation:
        request['generation'] = generation
    return request


def raw_value(value):
    if isinstance(value, dict):
        return value.get('rawValue')
    return value


def tool_rows(entries):
    """The exact tool payload of each `tool` entry, or no row for another kind."""
    rows = []
    for entry in entries:
        kind = entry.get('kind')
        if not isinstance(kind, dict) or set(kind) != {'tool'}:
            continue
        payload = kind['tool']
        if not isinstance(payload, dict) or set(payload) != {'_0'}:
            raise WireError('tool entry is not the Codable associated payload')
        tool = payload['_0']
        if not isinstance(tool, dict):
            raise WireError('tool entry has no tool summary')
        rows.append((entry, tool))
    return rows


def completed_tools_since(entries, excluded_tool_ids, tool_id=None):
    """Only a completed tool identity absent from the turn baseline may satisfy a wait.

    `turn_baseline()['tools']` holds toolIDs, not message IDs; matching on a message ID
    would let a historical tool whose ID was never excluded prove the current turn.
    """
    return [(entry, tool) for entry, tool in tool_rows(entries)
            if tool.get('state') == 'completed'
            and tool.get('toolID') not in excluded_tool_ids
            and (tool_id is None or tool.get('toolID') == tool_id)]


def permission_completion(entries, permission, excluded_tool_ids):
    """The reply's exact permission tool, yet to appear in the turn baseline.

    A permission that names its tool is matched by that ID only. A pre-plugin request
    without a tool ID is matched by the fixture tool's name, never by any other
    historical completed shell row.
    """
    tool_id = permission_tool_id(permission, excluded_tool_ids)
    for _, tool in tool_rows(entries):
        if tool.get('state') != 'completed' or tool.get('toolID') in excluded_tool_ids:
            continue
        if tool_id is not None:
            if tool.get('toolID') == tool_id:
                return tool
        elif tool.get('name') == 'fixture_permission':
            return tool
    return None


def footers_since(footers, excluded_boundary_ids):
    return [footer for footer in footers
            if footer.get('boundaryMessageID') not in excluded_boundary_ids]


def turn_result(status):
    """The structured previous-turn result, or None; never transcript content."""
    value = (status or {}).get('lastTurnResult')
    return value if isinstance(value, dict) else None


def current_turn_result(status, session, baseline):
    """A structured completed result belonging to the admitted current turn.

    The session-only match that previously satisfied this wait also accepts the retained
    warmup result or any earlier history. The result must be present, completed, bound to
    the same session, and carry an outcome identity distinct from the one observed before
    the turn started. Idle facts and HTTP acceptance carry no such result.
    """
    result = turn_result(status)
    if not result or not session:
        return None
    if raw_harness(result.get('session')) != session:
        return None
    if result.get('status') != 'completed':
        return None
    outcome = result.get('outcome')
    if not isinstance(outcome, str) or not outcome:
        return None
    if outcome == (baseline or {}).get('turnOutcome'):
        return None
    return result


def switch_turn_footer(footers, baseline, final_message):
    """The latest footer anchored on the admitted turn's final entry, or None."""
    if not isinstance(final_message, str) or not final_message:
        raise AssertionError('switched turn has no final entry identity')
    rows = [footer for footer in footers_since(footers, (baseline or {}).get('footers') or set())
            if str(footer.get('lastEntryID', '')).split(':')[0] == final_message]
    return rows[-1] if rows else None


def completed_switch_footer(footers, baseline, final_message):
    """The final footer is present and clean; a later interrupt marker fails immediately."""
    footer = switch_turn_footer(footers, baseline, final_message)
    if footer is None:
        return None
    if footer.get('interrupted'):
        raise AssertionError('switch implicitly interrupted the switched turn footer')
    return footer


def switch_turn_result_follows(result, footer, session, baseline):
    """The waited result is this turn's success and its final footer stays clean.

    This is re-read after the result wait so a footer that turns interrupted later fails.
    """
    checked = current_turn_result({'lastTurnResult': result}, session, baseline)
    if not checked or not footer or footer.get('interrupted'):
        return False
    return result == checked


def messages_since(messages, excluded_message_ids):
    return [message for message in messages if message.get('id') not in excluded_message_ids]


def permission_tool_id(permission, excluded_tool_ids):
    """A permission naming a historical tool cannot be the current turn's completion."""
    tool_id = permission.get('toolID')
    if tool_id is None:
        return None
    if tool_id in excluded_tool_ids:
        raise AssertionError('pending permission names a tool from a previous turn')
    return tool_id


def text_content(item):
    if not isinstance(item, dict) or set(item) != {'text'}:
        return None
    payload = item['text']
    if not isinstance(payload, dict) or set(payload) != {'_0'}:
        return None
    value = payload['_0']
    return value if isinstance(value, str) else None


def tool_detail_output(detail, expected):
    """Provider content, not the input command string, must prove the shell output."""
    if not isinstance(detail, dict):
        return False
    if detail.get('locallyLimited') is not False:
        return False
    if detail.get('providerCompleteness') != {'unknown': {}}:
        return False
    content = detail.get('content')
    if not isinstance(content, list):
        return False
    return any(text_content(item) is not None and expected in text_content(item)
               for item in content)


def _prompt_text(content):
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return ' '.join(_prompt_text(item.get('text') if isinstance(item, dict) else item)
                        for item in content)
    return ''


def _prompt_json(value):
    """Every string in the latest user prompt, including nested file parts."""
    if isinstance(value, str):
        return value
    if isinstance(value, dict):
        return ' '.join(_prompt_json(item) for item in value.values())
    if isinstance(value, list):
        return ' '.join(_prompt_json(item) for item in value)
    return ''


def attachment_prompt_evidence(body, name, content):
    """Only the latest scenario user prompt may prove the attachment reached the fixture.

    A file URI is materialized by the provider: the prompt carries the file name and its
    bytes inline (base64) rather than the literal text. Both the literal and base64 forms
    are checked inside that one latest prompt, never against earlier history.
    """
    messages = body.get('messages', []) if isinstance(body, dict) else []
    prompt = None
    for message in reversed(messages):
        if (message.get('role') == 'user'
                and re.search(r'case:([a-z][a-z-]*)', _prompt_text(message.get('content')))):
            prompt = message
            break
    if prompt is None:
        return {'name': False, 'content': False}
    encoded = base64.b64encode(content.encode()).decode()
    prompt_text = _prompt_json(prompt)
    return {'name': name in prompt_text,
            'content': content in prompt_text or encoded in prompt_text}


WIRE_SUPPORTED_FIELDS = [
    {'key': 'select', 'title': 'Fixture select', 'type': 'string',
     'options': [{'value': 'one', 'label': 'One'}, {'value': 'two', 'label': 'Two'}],
     'required': True, 'defaultValue': {'text': {'_0': 'two'}}},
    {'key': 'multi', 'title': 'Fixture multiselect', 'type': 'multiselect',
     'options': [{'value': 'a', 'label': 'A'}, {'value': 'b', 'label': 'B'}],
     'required': False, 'defaultValue': {'choices': {'_0': ['a']}}},
    {'key': 'agree', 'title': 'Fixture boolean', 'type': 'boolean',
     'required': False, 'defaultValue': {'bool': {'_0': True}}},
]

EXPECTED_UNSUPPORTED_REASON = ('This form contains an unsupported number field '
                               'and can only be completed in the TUI.')


def assert_supported_form(form, expected_id, session):
    if not isinstance(form, dict):
        raise AssertionError('pending supported form is not an object')
    if form.get('id') != expected_id:
        raise AssertionError('supported form identity changed')
    if form.get('title') != 'Fixture supported form':
        raise AssertionError('supported form title changed')
    if form.get('owner') != {'session': {'_0': {'rawValue': session}}}:
        raise AssertionError('supported form owner is not the selected session')
    presentation = form.get('presentation')
    if not isinstance(presentation, dict) or set(presentation) != {'supported'}:
        raise AssertionError('supported form presentation is not the supported case')
    fields = presentation['supported'].get('_0') if isinstance(presentation['supported'], dict) else None
    if not isinstance(fields, list) or len(fields) != len(WIRE_SUPPORTED_FIELDS):
        raise AssertionError('supported form fields changed')
    for actual, expected in zip(fields, WIRE_SUPPORTED_FIELDS):
        fields_equal(actual, expected)
    return form


def fields_equal(actual, expected):
    """Every supported field key must match the expected Swift-wire record exactly."""
    if not isinstance(actual, dict):
        raise AssertionError('supported field is not an object')
    for key, value in expected.items():
        if key == 'defaultValue':
            if actual.get(key) != value:
                raise AssertionError(f'{actual.get("key")} typed default changed')
            continue
        if key == 'options':
            options = actual.get(key)
            if not isinstance(options, list) or len(options) != len(value):
                raise AssertionError(f'{actual.get("key")} options changed')
            for actual_option, expected_option in zip(options, value):
                if set(actual_option) - {'value', 'label', 'description'}:
                    raise AssertionError('form option carries an unexpected field')
                if actual_option.get('value') != expected_option['value'] \
                        or actual_option.get('label') != expected_option['label']:
                    raise AssertionError('form option value or label changed')
            continue
        if actual.get(key) != value:
            raise AssertionError(f'{actual.get("key")} {key} changed')


def assert_unsupported_form(form, expected_id, session):
    if not isinstance(form, dict):
        raise AssertionError('pending unsupported form is not an object')
    if form.get('id') != expected_id:
        raise AssertionError('unsupported form identity changed')
    if form.get('title') != 'Fixture unsupported form':
        raise AssertionError('unsupported form title changed')
    if form.get('owner') != {'session': {'_0': {'rawValue': session}}}:
        raise AssertionError('unsupported form owner changed')
    if form.get('presentation') != {'unsupported': {'reason': EXPECTED_UNSUPPORTED_REASON}}:
        raise AssertionError('unsupported form reason changed')
    return form


def form_reply_values(fields):
    """Reply with the field's typed default value; no label or coercion fallback."""
    values = {}
    for field in fields:
        if not isinstance(field, dict):
            raise AssertionError('supported field is not an object')
        key, kind = field.get('key'), field.get('type')
        default = field.get('defaultValue')
        if kind == 'multiselect':
            if not isinstance(default, dict) or set(default) != {'choices'}:
                raise AssertionError(f'{key} has no typed multiselect default')
            selected = default['choices'].get('_0') if isinstance(default['choices'], dict) else None
            if not isinstance(selected, list) or not selected:
                raise AssertionError(f'{key} has no selected default values')
            values[key] = ('choices', selected)
        elif kind == 'boolean':
            if not isinstance(default, dict) or set(default) != {'bool'}:
                raise AssertionError(f'{key} has no typed boolean default')
            flag = default['bool'].get('_0') if isinstance(default['bool'], dict) else None
            if not isinstance(flag, bool):
                raise AssertionError(f'{key} has no boolean default')
            values[key] = ('bool', flag)
        elif kind == 'string':
            if not isinstance(default, dict) or set(default) != {'text'}:
                raise AssertionError(f'{key} has no typed text default')
            text = default['text'].get('_0') if isinstance(default['text'], dict) else None
            if not isinstance(text, str) or not text:
                raise AssertionError(f'{key} has no text default')
            options = field.get('options')
            if not isinstance(options, list) or text not in [item.get('value') for item in options]:
                raise AssertionError(f'{key} default is not one of its option values')
            values[key] = ('text', text)
        else:
            raise AssertionError(f'{key} has an unexpected supported type')
    return values


def typed_options(options):
    """The exact Codable options shape: agents/models/commands arrays with typed records."""
    if not isinstance(options, dict) or set(options) != {'agents', 'models', 'commands'}:
        raise AssertionError('conversation options are not the exact Codable shape')
    if any(not isinstance(options[key], list) for key in options):
        raise AssertionError('conversation option collections are not arrays')
    return options


EXPECTED_FIXTURE_AGENT = {'name': 'fixture-child'}
EXPECTED_FIXTURE_COMMAND = {'name': 'fixture-command', 'description': 'Fixture command'}


def second_project_configuration():
    """The child-only local project configuration; not merged into the shared selected file."""
    return {
        'agents': {'fixture-child': {'description': 'Fixture child agent', 'mode': 'primary'}},
        'commands': {'fixture-command': {'template': 'Fixture command template',
                                         'description': 'Fixture command'}},
    }


def raw_harness(value):
    """A HarnessSessionID is `{rawValue}`; native-tab identities are plain strings."""
    if isinstance(value, dict):
        return value.get('sessionID', value.get('rawValue'))
    return value


def fork_root_session(state, row, original):
    """A fork creates a new selected root tab; it is never a child selection."""
    fork = raw_value((state or {}).get('sessionID'))
    if not fork or fork == original:
        raise AssertionError('fork did not select a distinct new root session')
    if raw_value((state or {}).get('parent')) is not None:
        raise AssertionError('fork was represented as a child instead of a new root')
    row = row or {}
    tabs = [raw_harness(item) for item in row.get('openCodeConversationTabs') or []]
    if original not in tabs or fork not in tabs or len(tabs) != len(set(tabs)):
        raise AssertionError('fork root is not a distinct persisted conversation tab')
    if raw_harness(row.get('openCodeConversationSelected')) != fork:
        raise AssertionError('fork root is not the selected conversation tab')
    return fork


def conversation_tab_select_fence(row, terminal, attachment, owned_attachment, target):
    """The current GUI conversation owner and tab fence for one root select.

    Missing, stale, foreign or read-only facts refuse before the RPC is sent. The
    target must be one of the current durable roots, not a child or a foreign id.
    """
    row = row or {}
    if not isinstance(row, dict) or raw_value(row.get('id')) != raw_value(terminal):
        raise AssertionError('GUI root select row does not belong to the conversation terminal')
    if row.get('surface') != 'conversation':
        raise AssertionError('GUI root select requires the conversation surface')
    if owned_attachment != attachment:
        raise AssertionError('GUI root select controller attachment is stale')
    try:
        attachment_id = canonical_uuid(attachment, 'GUI root select controller attachment')
    except ValueError as error:
        raise AssertionError(str(error)) from None
    state = row.get('openCodeNativeTabs')
    if not isinstance(state, dict):
        raise AssertionError('GUI root select has no current tab state')
    try:
        bridge_id = canonical_uuid(state.get('bridgeID'), 'GUI root select tab bridge')
    except ValueError as error:
        raise AssertionError(str(error)) from None
    snapshot = state.get('snapshot')
    if not isinstance(snapshot, dict):
        raise AssertionError('GUI root select has no current tab snapshot')
    layout = snapshot.get('layoutGeneration')
    if isinstance(layout, bool) or not isinstance(layout, int) or layout < 0:
        raise AssertionError('GUI root select has no current layout generation')
    if state.get('controlsAvailable') is not True:
        raise Blocked('GUI root select tab controls are read-only')
    if snapshot.get('complete') is not True or snapshot.get('enabled') is not True:
        raise Blocked('GUI root select tab state is incomplete or disabled')
    roots = row.get('openCodeConversationTabs')
    if not isinstance(roots, list):
        raise AssertionError('GUI root select has no conversation root tabs')
    roots = [raw_harness(item) for item in roots]
    members = [raw_harness(item) for item in snapshot.get('tabs') or []]
    selected = raw_harness(row.get('openCodeConversationSelected'))
    if selected is not None and (selected not in roots or selected not in members):
        raise AssertionError('GUI root select current selection is not a current root tab')
    target = raw_harness(target)
    if not target or target not in roots or target not in members:
        raise AssertionError('GUI root select target is not a current root tab')
    if len(roots) != len(set(roots)) or len(members) != len(set(members)):
        raise AssertionError('GUI root select tab state has duplicate identities')
    return {'attachment': attachment_id, 'bridgeID': bridge_id, 'layoutGeneration': layout}


def assertTrueChild(child, parent, second_directory):
    """A true child keeps its parent and the authoritative moved location."""
    child = child or {}
    parent_id = raw_value(parent.get('id')) if isinstance(parent, dict) else parent
    identity = raw_value(child.get('id'))
    if not identity or identity == parent_id:
        raise AssertionError('child identity is missing or equals its parent')
    if raw_value(child.get('parentID')) != parent_id:
        raise AssertionError('child does not retain the verified parent')
    location = (child.get('location') or {}).get('directory')
    if location != second_directory:
        raise AssertionError('child did not resolve to the requested second directory')
    return identity


def child_family_facts(child, parent, second_directory):
    identity = assertTrueChild(child, parent, second_directory)
    parent = parent or {}
    parent_location = (parent.get('location') or {}).get('directory')
    if raw_value(parent.get('id')) != raw_value(child.get('parentID')):
        raise AssertionError('verified child parent identity changed')
    if not parent_location or parent_location == second_directory:
        raise AssertionError('child location is not distinct from its parent location')
    return identity


def assert_child_options(options):
    options = typed_options(options)
    agents = options['agents']
    commands = options['commands']
    models = options['models']
    if not agents or not commands or not models:
        raise AssertionError('child conversation did not load typed agent, model and command options')
    if EXPECTED_FIXTURE_AGENT not in agents:
        raise AssertionError('fixture child agent is missing from typed options')
    if EXPECTED_FIXTURE_COMMAND not in commands:
        raise AssertionError('fixture child command is missing from typed options')
    fixture_models = [model for model in models
                      if isinstance(model, dict)
                      and model.get('providerID') == 'muxhaven-fixture']
    if not fixture_models:
        raise AssertionError('fixture provider model is missing from typed options')
    for model in models:
        if not isinstance(model, dict) or set(model) != {
                'providerID', 'providerName', 'id', 'name', 'variants'}:
            raise AssertionError('model option is not the exact typed record')
        if not all(isinstance(model.get(key), str) and model[key]
                   for key in ('providerID', 'providerName', 'id', 'name')):
            raise AssertionError('model option has an empty typed identity')
        variants = model.get('variants')
        if not isinstance(variants, list) or not all(isinstance(item, str) for item in variants):
            raise AssertionError('model option variants are not typed strings')
    for agent in agents:
        if not isinstance(agent, dict) or set(agent) - {'name', 'colour'} or not isinstance(agent.get('name'), str):
            raise AssertionError('agent option is not a typed record')
        colour = agent.get('colour')
        if colour is not None and not isinstance(colour, int):
            raise AssertionError('agent colour is not an optional numeric value')
    for command in commands:
        if (not isinstance(command, dict)
                or set(command) - {'name', 'description'}
                or not isinstance(command.get('name'), str)
                or ('description' in command and not isinstance(command['description'], str))):
            raise AssertionError('command option is not a typed record')
    return options


# --- Conversation update tracking -------------------------------------------------------------

_UPDATE_KINDS = ('snapshot', 'entries', 'textDelta', 'bottom')
_UPDATE_KEYS = {
    'snapshot': {'sequence', '_1'},
    'entries': {'sequence', 'upserts', 'removed', 'messages', 'replyFooters'},
    'textDelta': {'sequence', 'entryID', 'delta'},
    'bottom': {'sequence', '_1'},
}


def conversation_update(payload):
    """Unwrap one OpenCodeConversationUpdate and return (kind, associated values).

    Swift encodes an enum as `{case: {kind: value}}`. Named associated values keep
    their labels; unnamed ones live under `_0`. The `HostResponse.Body` enum adds one
    outer `_0` around the update. Anything else is a wire fault, never guessed flat.
    """
    if isinstance(payload, dict) and set(payload) == {'_0'}:
        payload = payload['_0']
    if not isinstance(payload, dict):
        raise WireError('conversation update is not an object', category='update-object')
    present = [kind for kind in _UPDATE_KINDS if kind in payload]
    if len(present) != 1 or list(payload) != present:
        raise WireError('conversation update must carry exactly one kind', category='update-kind')
    kind = present[0]
    value = payload[kind]
    if not isinstance(value, dict) or set(value) != _UPDATE_KEYS[kind]:
        raise WireError(f'{kind} update has unexpected association keys', category='update-keys')
    return kind, value


def _update_sequence(value):
    if not isinstance(value, dict):
        raise WireError('conversation update payload is not an object', category='update-object')
    sequence = value.get('sequence')
    if not isinstance(sequence, int) or isinstance(sequence, bool):
        raise WireError('conversation update has no sequence', category='update-sequence')
    return sequence


class ConversationView:
    """Applies the exact public Codable update forms without inventing fields."""

    def __init__(self):
        self.sequence = None
        self.state = {}
        self.gap = False
        self.observed_interruptions = []

    def apply(self, payload):
        kind, value = conversation_update(payload)
        sequence = _update_sequence(value)
        if self.sequence is not None and sequence != self.sequence + 1:
            self.gap = True
        self.sequence = sequence
        if kind == 'snapshot':
            state = value.get('_1')
            if not isinstance(state, dict):
                raise WireError('snapshot has no state object', category='snapshot')
            self.state = state
        elif kind == 'entries':
            # Upserts replace rows by identity; `removed` deletes them; facts and footers replace.
            for key in ('upserts', 'removed', 'messages', 'replyFooters'):
                if not isinstance(value.get(key), list):
                    raise WireError(f'entries update has no {key} array', category='entries')
            current = self.state.get('entries') if isinstance(self.state.get('entries'), list) else []
            by_id = {entry.get('id'): entry for entry in current if isinstance(entry, dict)}
            for entry in value['upserts']:
                if not isinstance(entry, dict) or not isinstance(entry.get('id'), str):
                    raise WireError('entry upsert has no identity', category='entry')
                by_id[entry['id']] = entry
            removed = set(value['removed'])
            self.state['entries'] = [entry for key, entry in by_id.items()
                                     if key is not None and key not in removed]
            self.state['messages'] = value['messages']
            self.state['replyFooters'] = value['replyFooters']
        elif kind == 'bottom':
            bottom = value.get('_1')
            if not isinstance(bottom, dict):
                raise WireError('bottom update has no bottom object', category='bottom')
            self.state['bottom'] = bottom
        elif kind == 'textDelta':
            entry_id, delta = value.get('entryID'), value.get('delta')
            if not isinstance(entry_id, str) or not isinstance(delta, str):
                raise WireError('text delta update has no entry or text', category='text-delta')
            for entry in self.state.get('entries', []):
                if entry.get('id') != entry_id:
                    continue
                row = entry.get('kind')
                if not isinstance(row, dict) or set(row) != {'text'}:
                    raise WireError('text delta targets a non-text entry', category='text-delta')
                text = row['text'].get('_0') if isinstance(row['text'], dict) else None
                if not isinstance(text, str):
                    raise WireError('text delta targets malformed text', category='text-delta')
                row['text']['_0'] = text + delta
        self.observe()
        return kind

    def observe(self):
        """Retain the interrupted footer boundaries actually observed in this view.
        A staged revert can remove the footer afterwards; this keeps the interruption
        proof without retaining any transcript payload."""
        footers = self.state.get('replyFooters')
        if not isinstance(footers, list):
            return
        for footer in footers:
            if (footer.get('interrupted')
                    and footer.get('boundaryMessageID') not in self.observed_interruptions):
                self.observed_interruptions.append(footer.get('boundaryMessageID'))


# --- Host conversation client ------------------------------------------------------------------

class ConversationClient:
    """Minimal production RPC client. The only private state is the socket and update views."""

    def __init__(self, path):
        self.socket = socket.socket(socket.AF_UNIX)
        self.socket.settimeout(35)
        self.socket.connect(str(path))
        self.generation = None
        self.views = {}
        self.attachments = {}
        self.sequences = {}
        self.routes = {}
        self.attaching = None
        self.queued_updates = []
        self.queued_bytes = 0
        self.actions = []
        self.hello = self.call('hello', {'_0': 1})['hello']['_0']
        self.generation = self.hello['generation']

    def read(self, count):
        data = bytearray()
        while len(data) < count:
            chunk = self.socket.recv(count - len(data))
            if not chunk:
                raise RuntimeError('Disposable Host disconnected')
            data.extend(chunk)
        return bytes(data)

    def _route_update(self, response_id, payload):
        """Route one update to the attachment that owns its response correlation ID.

        A conversation update is a Host response body; its response ID is the request
        that owns the stream: an attach request or a conversation action. That correlation
        is the only routing key, so two attachments cannot mix. A frame for an attach
        request not yet acknowledged is held boundedly until that acknowledgement.
        """
        response_id = response_id.lower()
        attachment = self.routes.get(response_id)
        if attachment is not None:
            view = self.view(attachment)
            try:
                view.apply(payload)
            except WireError as error:
                raise error.contextual('update', 'update', 'update-shape') from None
            if view.gap:
                raise WireError('conversation update sequence gap', 'update', 'update', 'sequence-gap')
            return
        if self.attaching is not None and response_id == self.attaching:
            self.queued_bytes += len(json.dumps(payload))
            if len(self.queued_updates) >= QUEUED_UPDATE_LIMIT or self.queued_bytes > QUEUED_UPDATE_BYTES:
                raise ValueError('Host queued more conversation updates than the attachment can admit')
            self.queued_updates.append((response_id, payload))
            return
        raise WireError(f'conversation update for unknown attachment request {response_id}',
                        'update', 'update', 'route')

    def frame(self):
        size, = struct.unpack('!I', self.read(4))
        if size > FRAME_LIMIT:
            raise ValueError('Host frame exceeds 64 MiB')
        response = json.loads(self.read(size))
        body = response.get('body', {})
        payload = body.get('conversation')
        if payload is not None:
            self._route_update(str(response.get('id', '')), payload)
        return response

    def pump(self, timeout=0.2):
        """Read one available frame, or return None; never blocks on a quiet Host."""
        readable, _, _ = select.select([self.socket], [], [], timeout)
        return self.frame() if readable else None

    def send_request(self, operation, arguments=None, identity=None):
        request = host_request(operation, arguments, generation=self.generation, identity=identity)
        raw = json.dumps(request).encode()
        self.socket.sendall(struct.pack('!I', len(raw)) + raw)
        return request['id']

    def _failure(self, operation, body):
        detail = json.dumps(body.get('failure'), sort_keys=True)
        if any(token in detail for token in ('notRunning', 'unsupported', 'unavailable',
                                             'staleTarget', 'unconfirmed')):
            raise Blocked(f'Host refused {operation}: {detail}')
        raise WireError(f'Host refused {operation}: {detail}', operation, 'response', 'failure')

    def _session_value(self, operation, body):
        """A HostResponse `.session` body carries one TerminalSession under `_0`."""
        value = self._body_value(operation, body, 'session')
        if not isinstance(value, dict) or not isinstance(value.get('id'), dict):
            raise WireError(f'Host {operation} session body is not a terminal record',
                            operation, 'response', 'session')
        return value

    def _body_value(self, operation, body, key, keys=('_0',)):
        """Return the associated values of one HostResponse body case.

        Swift encodes each body case as `{case: {<association>: value}}`. A missing,
        extra or differently spelled key is a wire fault; this never falls back to an
        alias or a flat payload. Two-value cases such as `sessions` use `_0` and `_1`.
        """
        if not isinstance(body, dict) or set(body) != {key}:
            raise WireError(f'Host {operation} response body is not the {key} case',
                            operation, 'response', 'body')
        value = body[key]
        if not isinstance(value, dict) or set(value) != set(keys):
            raise WireError(f'Host {operation} response has unexpected association keys',
                            operation, 'response', 'association')
        values = [value[association] for association in keys]
        return values[0] if len(values) == 1 else values

    def call(self, operation, arguments=None, identity=None):
        identity = self.send_request(operation, arguments, identity=identity)
        while True:
            response = self.frame()
            if str(response.get('id', '')).lower() != identity.lower():
                continue
            body = response['body']
            if 'failure' in body:
                self._failure(operation, body)
            return body

    def supports_conversation(self, runtime_version=NATIVE_VERSION):
        # M1-C: the native direct-send path needs conversation revision 1 on the
        # actual connected Hello plus the launch policy that admits this exact
        # release (revision 5 for 2.2, revision 7 for 2.4). A UI snapshot is not
        # evidence for either revision.
        return hello_supports_conversation(self.hello, runtime_version)

    def create_conversation(self, request):
        body = self.call('createConversation', {'_0': request})
        return self._session_value('createConversation', body)

    def attach_conversation(self, terminal, revision=1):
        terminal = raw_value(terminal)
        identity = self.send_request(
            'attachConversation', conversation_attachment_arguments(terminal, revision))
        routing = identity.lower()
        self.attaching = routing
        self.queued_updates = []
        self.queued_bytes = 0
        try:
            while True:
                response = self.frame()
                if str(response.get('id', '')).lower() != routing:
                    continue
                body = response['body']
                if 'failure' in body:
                    self._failure('attachConversation', body)
                value = body.get('attachment')
                if value is None:
                    continue  # A queued update body; the acknowledgement follows.
                attachment = value['_0']
                if not isinstance(attachment, str):
                    raise WireError('attach conversation response has no attachment identity',
                                    'attachConversation', 'ack', 'attachment')
                controlling = value['_1']
                self.attachments[terminal] = attachment
                self.routes[routing] = attachment
                view = self.view(attachment)
                queued, self.queued_updates = self.queued_updates, []
                self.queued_bytes = 0
                self.attaching = None
                for queued_route, payload in queued:
                    if queued_route == routing:
                        try:
                            view.apply(payload)
                        except WireError as error:
                            raise error.contextual('attachConversation', 'update',
                                                   'update-shape') from None
                        if view.gap:
                            raise WireError('conversation update sequence gap',
                                            'attachConversation', 'update', 'sequence-gap')
                return attachment, controlling
        finally:
            if self.attaching == routing:
                self.attaching = None
                self.queued_updates = []
                self.queued_bytes = 0

    def view(self, attachment):
        return self.views.setdefault(attachment, ConversationView())

    def conversation_action(self, terminal, attachment, action):
        terminal = raw_value(terminal)
        sequence = self.sequences.get(attachment, 0) + 1
        self.sequences[attachment] = sequence
        identity = self.send_request(
            'conversationAction',
            conversation_action_arguments(terminal, attachment, sequence, action))
        self.actions.append({'terminal': terminal, 'attachment': attachment,
                             'sequence': sequence, 'action': action})
        routing = identity.lower()
        # Any update carried on this action's response is still owned by this attachment.
        self.routes[routing] = attachment
        try:
            while True:
                response = self.frame()
                if str(response.get('id', '')).lower() != routing:
                    continue
                body = response['body']
                if 'failure' in body:
                    self._failure('conversationAction', body)
                # An action acknowledgement is `.ok`; a body of any other case is a fault.
                if set(body) != {'ok'}:
                    raise WireError('conversationAction response is not an acknowledgement',
                                    'conversationAction', 'ack', 'ack')
                return body
        finally:
            self.routes.pop(routing, None)

    def tool_detail(self, terminal, session, message_id, tool_id):
        body = self.call('conversationToolDetail',
                         conversation_detail_arguments(terminal, session, message_id, tool_id))
        return self._body_value('conversationToolDetail', body, 'conversationToolDetail')

    def load_older(self, terminal, session):
        return self.call('conversationLoadOlder', conversation_older_arguments(terminal, session))

    def files(self, terminal, query):
        body = self.call('conversationFiles', conversation_files_arguments(terminal, query))
        value = self._body_value('conversationFiles', body, 'conversationFiles')
        if not isinstance(value, list) or not all(isinstance(item, str) for item in value):
            raise WireError('conversationFiles response is not an array of paths',
                            'conversationFiles', 'response', 'files')
        return value

    def switch_surface(self, terminal, target, attachment, draft=None, identity=None):
        """`attachment` is the current owning attachment; `HostRequest.id` is the operation ID."""
        body = self.call('switchSurface',
                         switch_surface_arguments(terminal, target, attachment, draft),
                         identity=identity)
        return self._session_value('switchSurface', body)

    def select_tab(self, terminal, attachment, bridge_id, layout_generation, session_id):
        """Select a conversation root through the existing typed tab-operation RPC."""
        body = self.call('openCodeTabOperation',
                         select_tab_arguments(terminal, attachment, bridge_id,
                                              layout_generation, session_id))
        if set(body) != {'ok'}:
            raise WireError('openCodeTabOperation response is not an acknowledgement',
                            'openCodeTabOperation', 'ack', 'ack')
        return body

    def row(self, terminal):
        terminal = raw_value(terminal)
        sessions, _ = self._body_value('list', self.call('list'), 'sessions', ('_0', '_1'))
        return next((row for row in sessions if raw_value(row['id']) == terminal), None)

    def attach_pty(self, terminal):
        terminal = raw_value(terminal)
        body = self.call('attach', {'_0': terminal_identifier(terminal)})
        value = self._body_value('attach', body, 'attachment', ('_0', '_1'))
        attachment, controlling = value
        if not isinstance(attachment, str):
            raise WireError('attach response attachment is not a UUID string',
                            'attach', 'ack', 'attachment')
        try:
            parsed = uuid.UUID(attachment)
        except ValueError:
            raise WireError('attach response attachment is not a UUID',
                            'attach', 'ack', 'attachment') from None
        if str(parsed).upper() != attachment.upper():
            raise WireError('attach response attachment is not a canonical UUID',
                            'attach', 'ack', 'attachment')
        if not isinstance(controlling, bool):
            raise WireError('attach response controlling value is not a boolean',
                            'attach', 'ack', 'attachment')
        if not controlling:
            # The ack is authoritative: a read-only attachment must never be used as
            # the switch controller.
            raise Blocked('attach response did not grant control')
        return attachment, controlling

    def close(self):
        try:
            self.socket.close()
        except OSError:
            pass


# --- Fixture model and private plugin ----------------------------------------------------------

# The scripted provider's retry texts are shared evidence, not turns copied from history:
# the first post-output attempt must stay a terminal partial and only a new assistant
# row may carry the expected final reply. Pre-output retry settles the same row instead.
RETRY_PARTIAL_REPLY = 'fixture retry partial '
RETRY_FINAL_REPLY = 'fixture retry answer'


class ScriptedFixtureModel(http.server.BaseHTTPRequestHandler):
    """Loopback OpenAI-compatible fixture. Inputs are drained, never logged or retained."""
    requests = 0
    directory = None
    completion_gate = None
    revert_gate = None
    last_prompt = None

    def log_message(self, *args):
        pass

    @staticmethod
    def _content_text(content):
        if isinstance(content, str):
            return content
        if isinstance(content, list):
            return ' '.join(item.get('text', '') for item in content if isinstance(item, dict))
        return ''

    def _case(self, body):
        """The latest explicit scenario marker in the latest prompt, never all history."""
        for message in reversed(body.get('messages', [])):
            if message.get('role') != 'user':
                continue
            matches = re.findall(r'case:([a-z][a-z-]*)', self._content_text(message.get('content')))
            if matches:
                return matches[-1]
        return 'text'

    def _turn_results(self, body):
        """Tool results after the latest scenario prompt; historical results do not count."""
        messages = body.get('messages', [])
        start = 0
        for index in reversed(range(len(messages))):
            message = messages[index]
            if message.get('role') == 'user' and re.search(
                    r'case:([a-z][a-z-]*)', self._content_text(message.get('content'))):
                start = index
                break
        return [message for message in messages[start:]
                if message.get('role') == 'tool']

    def _attempt(self, case):
        """Fixture-owned attempt count; the model never forges a provider identity."""
        directory = self.directory
        if not directory:
            return 1
        path = Path(directory) / f'{case}-attempts'
        try:
            current = int(path.read_text())
        except (OSError, ValueError):
            current = 0
        current += 1
        try:
            descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(descriptor, 'wb') as stream:
                stream.write(str(current).encode())
        except OSError:
            pass
        return current

    def _chunks(self, case, body, attempt=None):
        results = self._turn_results(body)
        steps = {'tool': 1, 'switch-tool': 1, 'multi-step': 2}.get(case)
        if steps is not None and len(results) < steps:
            arguments = {'command': {
                'switch-tool': switch_tool_command(),
                'multi-step': 'printf multi-step-tool',
            }.get(case, 'printf fixture-tool-output')}
            # Each call in this turn gets a fresh identity; a historical result before the
            # current prompt never suppresses a later tool step.
            call_id = f'call_fixture_{len(results) + 1}'
            yield ({'role': 'assistant',
                    'tool_calls': [{
                        'index': 0, 'id': call_id, 'type': 'function',
                        'function': {'name': 'shell', 'arguments': json.dumps(arguments)}}]}, None)
            yield {}, 'tool_calls'
            return
        if case == 'permission' and not results:
            yield ({'role': 'assistant', 'tool_calls': [{
                'index': 0, 'id': 'call_fixture_permission', 'type': 'function',
                'function': {'name': 'fixture_permission', 'arguments': '{}'}}]}, None)
            yield {}, 'tool_calls'
            return
        if case in ('form-supported', 'form-unsupported') and not results:
            variant = 'supported' if case == 'form-supported' else 'unsupported'
            yield ({'role': 'assistant', 'tool_calls': [{
                'index': 0, 'id': 'call_fixture_form', 'type': 'function',
                'function': {'name': 'fixture_form', 'arguments': json.dumps({'variant': variant})}}]}, None)
            yield {}, 'tool_calls'
            return
        if case == 'tool-fail' and not results:
            # A real built-in tool failure produced by the fixture plugin's typed
            # throw, not a fabricated provider event.
            yield ({'role': 'assistant', 'tool_calls': [{
                'index': 0, 'id': 'call_fixture_tool_fail', 'type': 'function',
                'function': {'name': 'fixture_tool_fail', 'arguments': '{}'}}]}, None)
            yield {}, 'tool_calls'
            return
        if case == 'rate':
            # Hold the current step before any output. The previous turn's streamed
            # step and completed footer remain observable while this turn has no
            # rate of its own. Same-turn unstreamed-step inheritance is covered by
            # the Host projection fixture because the loopback provider cannot
            # keep an intermediate step both started and unread reliably.
            waiting = Path(self.directory or '/private/tmp') / 'rate-waiting'
            released = Path(self.directory or '/private/tmp') / 'rate-go'
            try:
                write_private(waiting, b'waiting')
            except OSError:
                pass
            deadline = time.monotonic() + 45
            while not released.exists() and time.monotonic() < deadline:
                time.sleep(.05)
            time.sleep(.75)
            for index in range(3):
                yield ({'role': 'assistant' if index == 0 else None,
                        'content': ('fixture rate answer ' if index == 0 else '') + f'{index} '}, None)
                time.sleep(.20)
            yield {}, 'stop', {'prompt_tokens': 12, 'completion_tokens': 24,
                               'total_tokens': 36}
            return
        if case in ('retry-before', 'retry-after'):
            attempt = self._attempt(case) if attempt is None else attempt
            if attempt == 1:
                if case == 'retry-after':
                    # A truncated provider stream after output: the runtime's retry
                    # must allocate a fresh assistant instead of continuing this row.
                    yield ({'role': 'assistant',
                            'content': RETRY_PARTIAL_REPLY}, None)
                return
        answer = {
            'tool': 'fixture tool answer',
            'switch-tool': 'fixture switch tool answer',
            'multi-step': 'fixture multi-step answer',
            'permission': 'fixture permission answer',
            'form-supported': 'fixture supported form answer',
            'form-unsupported': 'fixture unsupported form answer',
            'interrupt': 'fixture interrupt answer',
            'queued': 'fixture queued answer',
            'revert': 'fixture revert answer',
            'revert-running': 'fixture revert answer',
            'fork': 'fixture fork answer',
            'child': 'fixture child answer',
            'two-dirs': 'fixture two directories answer',
            'compact': 'fixture compaction answer',
            'send': 'fixture send answer',
            'retry-before': RETRY_FINAL_REPLY,
            'retry-after': RETRY_FINAL_REPLY,
        }.get(case, 'fixture answer')
        if case in ('slow', 'revert-running'):
            for index in range(24):
                yield ({'role': 'assistant' if index == 0 else None,
                        'content': ('fixture slow answer ' if index == 0 else '') + f'{index} '}, None)
                time.sleep(.25)
            yield {}, 'stop', {'prompt_tokens': 12, 'completion_tokens': 24,
                               'total_tokens': 36}
            return
        if case == 'multi-step':
            # A real provider time-to-first-token before the final answer step.
            time.sleep(.75)
            for index in range(3):
                yield ({'role': 'assistant' if index == 0 else None,
                        'content': ('fixture multi-step answer ' if index == 0 else '') + f'{index} '}, None)
                time.sleep(.20)
            yield {}, 'stop', {'prompt_tokens': 12, 'completion_tokens': 24,
                               'total_tokens': 36}
            return
        if case == 'rate':
            # Hold the first step of a fresh turn before any output. The gate asserts
            # the running rate is absent while the previous turn's streamed step is
            # still the only authoritative token window.
            waiting = Path(self.directory or '/private/tmp') / 'rate-waiting'
            released = Path(self.directory or '/private/tmp') / 'rate-go'
            try:
                write_private(waiting, b'waiting')
            except OSError:
                pass
            deadline = time.monotonic() + 45
            while not released.exists() and time.monotonic() < deadline:
                time.sleep(.05)
            time.sleep(.75)
            for index in range(3):
                yield ({'role': 'assistant' if index == 0 else None,
                        'content': ('fixture rate answer ' if index == 0 else '') + f'{index} '}, None)
                time.sleep(.20)
            yield {}, 'stop', {'prompt_tokens': 12, 'completion_tokens': 24,
                               'total_tokens': 36}
            return
        yield ({'role': 'assistant', 'content': answer}, None)
        yield {}, 'stop', {'prompt_tokens': 12, 'completion_tokens': 24,
                           'total_tokens': 36}

    def do_POST(self):
        length = int(self.headers.get('Content-Length', '0'))
        if not 0 <= length <= 1048576 or self.path != '/v1/chat/completions':
            self.send_error(400)
            return
        raw = self.rfile.read(length)
        body = {}
        try:
            decoded = json.loads(raw)
            if isinstance(decoded, dict):
                body = decoded
            ScriptedFixtureModel.last_prompt = body
            case = self._case(body)
        except (ValueError, TypeError):
            case = 'text'
        tools = json.dumps(body.get('tools', []))
        if self.directory:
            name = ('fixture-tools-loaded' if 'fixture_permission' in tools and 'fixture_form' in tools
                    else 'fixture-tools-missing')
            marker = Path(self.directory) / name
            if not marker.exists():
                try:
                    write_private(marker, name.encode())
                except OSError:
                    pass
        del raw
        case_attempt = self._attempt(case) if case in ('retry-before', 'retry-after') else None
        if case == 'retry-before' and case_attempt == 1:
            # A provider failure before any output. The runtime retries the same
            # assistant row instead of inventing a second one.
            self.send_error(500)
            return
        type(self).requests += 1
        self.send_response(200)
        self.send_header('Content-Type', 'text/event-stream')
        self.end_headers()
        try:
            for item in self._chunks(case, body, attempt=case_attempt):
                delta, finish = item[0], item[1]
                usage = item[2] if len(item) > 2 else None
                if usage is None and finish in ('tool_calls', 'stop'):
                    usage = {'prompt_tokens': 12,
                             'completion_tokens': 18 if finish == 'tool_calls' else 24,
                             'total_tokens': 30 if finish == 'tool_calls' else 36}
                time.sleep(.05)
                payload = {'id': 'fixture', 'object': 'chat.completion.chunk',
                           'created': int(time.time()), 'model': 'model',
                           'choices': [{'index': 0, 'delta': delta, 'finish_reason': finish}]}
                if usage is not None:
                    # Provider-reported usage is real model metadata, not an
                    # OpenCode time or SSE event; it gives 2.4 a token window.
                    payload['usage'] = usage
                self.wfile.write(('data: ' + json.dumps(payload) + '\n\n').encode())
                self.wfile.flush()
                if case == 'retry-after' and case_attempt == 1:
                    # End the response body without [DONE] after real output.
                    self.close_connection = True
                    return
            self.wfile.write(b'data: [DONE]\n\n')
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            pass


PLUGIN_PACKAGE = {
    'name': 'muxhaven-fixture-plugin',
    'version': '1.0.0',
    'type': 'module',
    'exports': {'.': './server.js'},
}

PLUGIN_SERVER_TEMPLATE = r'''import { writeFileSync } from "node:fs"

export default {
  id: "muxhaven.fixture.conversation",
  async setup(ctx) {
    const directory = ctx.options && typeof ctx.options.directory === "string" ? ctx.options.directory : null
    const mark = (name) => {
      if (!directory) return
      try { writeFileSync(directory + "/" + name, name, { mode: 0o600, flag: "w" }) } catch {}
    }
    if (ctx.app && ctx.app.version !== __MUXHAVEN_FIXTURE_RUNTIME_VERSION__) { mark("fixture-version-mismatch"); return }

    try {
      await ctx.tool.transform((editor) => editor.add({
        name: "fixture_permission",
        options: { codemode: false },
        description: "Request one disposable fixture permission and return after approval.",
        input: { type: "object", properties: {}, additionalProperties: false },
        execute: async (_input, context) => {
          try {
            await ctx.permission.assert({
              sessionID: context.sessionID,
              agent: context.agent,
              source: { type: "tool", messageID: context.messageID, id: context.id },
              action: "fixture",
              resources: ["fixture-resource"],
              save: ["fixture-resource"],
            })
          } catch (error) {
            mark("permission-answer-failed")
            throw error
          }
          return { content: "fixture permission granted" }
        },
      }))
    } catch { mark("permission-api-missing") }

    try {
      await ctx.tool.transform((editor) => editor.add({
        name: "fixture_form",
        options: { codemode: false },
        description: "Stage one disposable supported or unsupported form request for the TUI producer.",
        input: {
          type: "object",
          properties: { variant: { type: "string" } },
          required: ["variant"],
          additionalProperties: false,
        },
        execute: async (input, context) => {
          // PromiseContext exposes no form API. The verified producer is the disposable
          // TUI client's full client `api.client.session.form.create`; this tool only
          // stages the Host-observed request so that driver can prove its binding first.
          if (!directory) return { content: "fixture form directory unavailable" }
          const variant = input.variant === "unsupported" ? "unsupported" : "supported"
          try {
            writeFileSync(directory + "/form-request-" + variant + ".json",
              JSON.stringify({ sessionID: context.sessionID, variant }),
              { mode: 0o600, flag: "w" })
          } catch { mark("form-request-failed"); return { content: "fixture form request failed" } }
          return { content: "fixture form requested" }
        },
      }))
    } catch { mark("form-tool-missing") }

    try {
      await ctx.tool.transform((editor) => editor.add({
        name: "fixture_tool_fail",
        options: { codemode: false },
        description: "Fail once with the fixture's typed tool error.",
        input: { type: "object", properties: {}, additionalProperties: false },
        execute: async () => {
          throw new Error("fixture typed tool failure")
        },
      }))
    } catch { mark("tool-fail-api-missing") }

    try {
      await ctx.session.hook("compaction", async (event) => {
        event.result = { summary: "fixture compaction summary" }
      })
    } catch { mark("compaction-hook-missing") }

    try {
      // Keep the fixture's retry observable without the default multi-second
      // backoff. The hook changes only the fixture-owned disposable session.
      await ctx.session.hook("retry", async (event) => {
        if (event.decision?.retry) event.decision = { retry: true, delay: 0 }
      })
    } catch { mark("retry-hook-missing") }
  },
}
'''


def plugin_server(runtime_version=NATIVE_VERSION):
    """The fixture plugin source bound to the exact runtime it must run under.

    The generated guard compares `ctx.app.version` with this exact release, so a
    mismatched runtime marks `fixture-version-mismatch` and registers no tools.
    The version is encoded as a JS string literal rather than interpolated raw.
    """
    if runtime_version not in RUNTIME_VERSIONS:
        raise ValueError(f'unreviewed runtime version: {runtime_version}')
    literal = json.dumps(runtime_version)
    if '__MUXHAVEN_FIXTURE_RUNTIME_VERSION__' not in PLUGIN_SERVER_TEMPLATE:
        raise AssertionError('fixture plugin template lacks the version binding point')
    return PLUGIN_SERVER_TEMPLATE.replace('__MUXHAVEN_FIXTURE_RUNTIME_VERSION__', literal)


def write_fixture_plugin(base, runtime_version=NATIVE_VERSION):
    source = plugin_server(runtime_version)
    directory = base / 'fixture-plugin'
    directory.mkdir(mode=0o700)
    write_private(directory / 'package.json', json.dumps(PLUGIN_PACKAGE).encode())
    write_private(directory / 'server.js', source.encode())
    return directory


def conversation_fixture_configuration(base, port, runtime_version=NATIVE_VERSION):
    """The same disposable v2 profile as real-smoke with tools and the fixture plugin enabled."""
    config = smoke().fixture_configuration(runtime_version, port)
    provider = config['providers']['muxhaven-fixture']
    provider['models']['model']['capabilities']['tools'] = True
    # Ordered V2 permission rules: the default agent allows '*', so this exact ask rule is
    # the only source of the fixture permission request. It stays inside this disposable config.
    config['permissions'] = [{'action': 'fixture', 'resource': 'fixture-resource', 'effect': 'ask'}]
    config['plugins'] = [{'package': str(base / 'fixture-plugin'),
                          'options': {'directory': str(base)}}]
    return config


def prepare_second_project(base):
    """The second child location owns its fixture project config, outside the shared file.

    The native gate denies outbound network. A non-VCS location makes OpenCode's
    filesystem search bootstrap ripgrep by download, so the child is a real VCS
    root; the provider then uses its bundled local index for the file listing.
    """
    project = Path(base) / 'project-second'
    project.mkdir(mode=0o700, exist_ok=True)
    path = project / 'opencode.json'
    if not path.exists():
        write_private(path, json.dumps(second_project_configuration()).encode())
    if not (project / '.git').exists():
        environment = dict(os.environ, GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL='/dev/null',
                           GIT_TERMINAL_PROMPT='0')
        try:
            subprocess.run(
                ['git', 'init', '--quiet', str(project)],
                check=True, env=environment, stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)
            subprocess.run(
                ['git', '-C', str(project), 'add', 'opencode.json'],
                check=True, env=environment, stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)
            subprocess.run(
                ['git', '-C', str(project), '-c', 'user.name=MuxHaven Fixture',
                 '-c', 'user.email=fixture@invalid', '-c', 'commit.gpgSign=false',
                 'commit', '--quiet', '-m', 'fixture'],
                check=True, env=environment, stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)
        except (OSError, subprocess.SubprocessError) as error:
            raise Blocked('child fixture git repository unavailable') from error
    return project


# --- Native orchestration ----------------------------------------------------------------------

@dataclass
class ScenarioResult:
    name: str
    status: str
    detail: str = ''

    def __post_init__(self):
        if self.status not in ('pass', 'fail', 'blocked'):
            raise ValueError(f'unknown scenario status {self.status}')


@dataclass
class NativeReport:
    directory: str
    scenarios: list = field(default_factory=list)
    blocked: str = None
    error: str = None
    cleanup_failures: list = field(default_factory=list)
    fixture_requests: int = 0
    runtime_version: str = NATIVE_VERSION
    source_version: str = None
    evidence_version: str = None

    @property
    def passed(self):
        return (not self.blocked and not self.error and not self.cleanup_failures
                and bool(self.scenarios) and all(item.status == 'pass' for item in self.scenarios))


def private_directory(prefix='mh-conversation-'):
    root = '/private/tmp' if Path('/private/tmp').is_dir() else None
    base = Path(tempfile.mkdtemp(prefix=prefix, dir=root))
    base.chmod(0o700)
    return base


def write_private(path, data):
    descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(descriptor, 'wb') as stream:
        stream.write(data)


def write_private_atomic(path, data):
    """Replace a gate file only after its complete JSON is on disk.

    The disposable TUI polls these paths without a lock. Truncating the live
    path would let a poll observe a partial document and permanently dispose
    the producer, so the replacement is atomic within the same directory.
    """
    path = Path(path)
    temporary = path.with_name(f'.{path.name}.{uuid.uuid4().hex}.tmp')
    descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        with os.fdopen(descriptor, 'wb') as stream:
            stream.write(data)
        os.replace(temporary, path)
    except BaseException:
        try:
            temporary.unlink()
        except FileNotFoundError:
            pass
        raise


def native_environment(base, opencode):
    return smoke().sanitized_environment(Path(base), Path(opencode))


def fixture_login_environment(base, environment):
    """Use the same disposable login environment for Host and editor surfaces.

    The Host captures a zsh login environment for a conversation but starts a TUI
    from its own base environment. Capturing once, from the same sanitized input,
    keeps the provider service key identical without reading a personal profile.
    """
    project = Path(base) / 'project'
    try:
        result = subprocess.run(
            ['/bin/zsh', '-lic', 'exec /usr/bin/env -0'],
            env=environment, cwd=project, stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=15,
        )
    except (OSError, subprocess.SubprocessError) as error:
        raise Blocked(f'fixture login environment unavailable: {type(error).__name__}') from None
    if result.returncode != 0 or len(result.stdout) > 1_048_576:
        raise Blocked('fixture login environment capture failed')
    parsed = {}
    for item in result.stdout.split(b'\0'):
        if b'=' not in item:
            continue
        key, value = item.split(b'=', 1)
        try:
            parsed[key.decode()] = value.decode()
        except UnicodeDecodeError:
            raise Blocked('fixture login environment was not UTF-8') from None
    if not parsed.get('HOME') or not parsed.get('PATH'):
        raise Blocked('fixture login environment lacks HOME or PATH')
    return parsed


def completion_gate_paths(base):
    """Private fixture-owned files; the tool itself waits for the released marker."""
    gate = Path(base) / 'switch-tool.completion'
    return gate, Path(str(gate) + '.released')


def switch_tool_command():
    gate, released = completion_gate_paths(ScriptedFixtureModel.directory or '/private/tmp')
    # A bounded shell loop; the gate is fixture-owned, never a timing assumption.
    return (f'i=0; while [ ! -f {shlex.quote(str(released))} ] && [ "$i" -lt 240 ]; do '
            f'sleep 0.25; i=$((i+1)); done; printf switch-tool-output')


# --- Host-created TUI form producer ------------------------------------------------------------
#
# The server plugin runs inside PromiseContext, which exposes no form API. The verified producer
# is the full client available to a disposable TUI plugin: `api.client.session.form.create`.
# The driver proves ownership before mutating: the producer core PID must be the single owned
# `serve --stdio` core and the target must be the Host-observed session at its location.

FORM_SUPPORTED_FIELDS = [
    {'key': 'select', 'title': 'Fixture select', 'type': 'string', 'required': True,
     'options': [{'value': 'one', 'label': 'One'}, {'value': 'two', 'label': 'Two'}], 'default': 'two'},
    {'key': 'multi', 'title': 'Fixture multiselect', 'type': 'multiselect',
     'options': [{'value': 'a', 'label': 'A'}, {'value': 'b', 'label': 'B'}], 'default': ['a']},
    {'key': 'agree', 'title': 'Fixture boolean', 'type': 'boolean', 'default': True},
]

FORM_UNSUPPORTED_FIELDS = [
    {'key': 'count', 'title': 'Fixture number', 'type': 'number', 'required': True},
    {'key': 'follow', 'title': 'Fixture conditional', 'type': 'string',
     'when': [{'key': 'count', 'op': 'eq', 'value': 1}]},
    {'key': 'external', 'title': 'Fixture external', 'type': 'external',
     'url': 'https://example.invalid/fixture'},
]

FORM_DRIVER = r'''import { readFileSync, writeFileSync } from "node:fs"

function start(api) {
  const terminal = process.env.MUXHAVEN_TERMINAL_ID
  if (!/^[0-9a-f-]{36}$/i.test(terminal ?? "")) return () => {}
  const formGate = __GATES__ + "/" + terminal.toUpperCase() + ".json"
  const actionGate = __ACTIONS__ + "/" + terminal.toUpperCase() + ".json"
  const deadline = Date.now() + 3600000
  const handled = new Set()
  let disposed = false
  let busy = false
  const finish = () => { disposed = true; clearInterval(timer) }
  const record = (path, value) => { try { writeFileSync(path + ".result", JSON.stringify(value), { mode: 0o600 }) } catch {} }
  const mode = () => api.keymap?.mode?.current?.()
  const baseMode = () => mode() === "base"
  // A 2.2.5 form-free session route starts the composer when it is shown, so the
  // child guard accepts either normal text-entry state. Every other mode means a
  // native dialog owns input; identity, location and route checks stay separate.
  const normalInputMode = () => mode() === "base" || mode() === "composer"
  const read = path => {
    try { return JSON.parse(readFileSync(path, "utf8")) }
    catch (error) { return error.code === "ENOENT" ? null : { invalid: true } }
  }
  const stopped = (path, request) => {
    if (!disposed) return false
    record(path, { serial: request?.serial, variant: request?.variant, action: request?.action, blocked: "disposed" })
    return true
  }
  const sleep = ms => new Promise(resolve => setTimeout(resolve, ms))
  async function waitFor(predicate, timeout = 15000) {
    const end = Date.now() + timeout
    while (Date.now() < end) {
      if (disposed) return false
      try { if (await predicate()) return true } catch {}
      await sleep(50)
    }
    return false
  }
  async function serverInfo() {
    if (typeof api.client?.server?.info !== "function") return null
    return await api.client.server.info()
  }
  async function sessionAt(sessionID, location) {
    if (typeof api.client?.session?.get !== "function") return null
    const value = await api.client.session.get({ sessionID })
    return value && value.id === sessionID && value.location?.directory === location ? value : null
  }
  // Read core before session/location; callers must check disposal/route/base after this await.
  async function ownedIdentity(sessionID, location, expectedCore, parentID) {
    const info = await serverInfo()
    const value = await sessionAt(sessionID, location)
    if (!info || typeof info.pid !== "number" || info.pid !== expectedCore) {
      return { blocked: "wrong-core", corePID: info?.pid ?? null, value: null }
    }
    if (!value) return { blocked: "wrong-session", corePID: info.pid, value: null }
    if (parentID !== undefined && (value.parentID ?? null) !== parentID) {
      return { blocked: "wrong-session", corePID: info.pid, value: null }
    }
    return { blocked: null, corePID: info.pid, value }
  }
  function routeMatches(sessionID) {
    const route = api.ui?.router?.current?.()
    return route?.type === "session" && route.sessionID === sessionID
  }
  function tabs() {
    if (typeof api.ui?.tabs?.list !== "function") return []
    return api.ui.tabs.list().map(tab => ({ sessionID: tab.sessionID, active: tab.active === true }))
  }
  function findTab(sessionID) { return tabs().find(tab => tab.sessionID === sessionID) }
  async function bindRoot(sessionID, location) {
    if (typeof api.data?.session?.sync !== "function" || typeof api.data?.session?.get !== "function"
        || typeof api.data?.session?.root !== "function") return "data-api-missing"
    await api.data.session.sync(sessionID, { children: true })
    const info = api.data.session.get(sessionID)
    if (!info || api.data.session.root(sessionID) !== sessionID) return "wrong-family-root"
    if (!await sessionAt(sessionID, location)) return "wrong-session"
    if (!api.ui?.tabs || !api.ui?.router) return "tabs-api-missing"
    if (api.ui.tabs.enabled?.() !== true) return "tabs-disabled"
    if (!api.ui.tabs.open(sessionID)) return "tabs-open-refused"
    if (!api.ui.tabs.focus(sessionID)) return "tabs-focus-refused"
    const confirmed = await waitFor(() => routeMatches(sessionID) && findTab(sessionID)?.active === true)
    return confirmed ? null : "tabs-route-unconfirmed"
  }
  async function form(request) {
    if (stopped(formGate, request)) return
    if (typeof api.client?.session?.form?.create !== "function") {
      record(formGate, { serial: request.serial, variant: request.variant, blocked: "form-api-missing" })
      return
    }
    if (typeof api.client?.server?.info !== "function" || typeof api.client?.session?.get !== "function") {
      record(formGate, { serial: request.serial, variant: request.variant, blocked: "form-client-missing" })
      return
    }
    if (!baseMode()) {
      record(formGate, { serial: request.serial, variant: request.variant, blocked: "native-dialog-open" })
      return
    }
    const initial = await ownedIdentity(request.sessionID, request.location, request.corePID)
    if (stopped(formGate, request)) return
    if (initial.blocked || !baseMode()) {
      record(formGate, { serial: request.serial, variant: request.variant,
                         blocked: initial.blocked || "native-dialog-open" })
      return
    }
    const bind = await bindRoot(request.sessionID, request.location)
    if (stopped(formGate, request)) return
    if (bind) {
      record(formGate, { serial: request.serial, variant: request.variant, blocked: bind })
      return
    }
    // Nothing awaits between the final local guards and create.
    const owned = await ownedIdentity(request.sessionID, request.location, request.corePID)
    if (stopped(formGate, request)) return
    if (owned.blocked) {
      record(formGate, { serial: request.serial, variant: request.variant, blocked: owned.blocked })
      return
    }
    if (!routeMatches(request.sessionID)) {
      record(formGate, { serial: request.serial, variant: request.variant, blocked: "wrong-session" })
      return
    }
    if (!baseMode()) {
      record(formGate, { serial: request.serial, variant: request.variant, blocked: "native-dialog-open",
                         mode: mode() })
      return
    }
    const created = await api.client.session.form.create({
      sessionID: request.sessionID,
      title: request.variant === "unsupported" ? "Fixture unsupported form" : "Fixture supported form",
      fields: request.variant === "unsupported" ? __UNSUPPORTED__ : __SUPPORTED__,
    })
    if (stopped(formGate, request)) return
    if (!created?.id) {
      record(formGate, { serial: request.serial, variant: request.variant, blocked: "form-create-request" })
      return
    }
    record(formGate, { serial: request.serial, variant: request.variant, blocked: null, created: created.id,
                       sessionID: request.sessionID, location: request.location, corePID: owned.corePID })
  }
  async function action(request) {
    if (stopped(actionGate, request)) return
    if (request.action === "cancel-form") {
      if (typeof api.client?.server?.info !== "function" || typeof api.client?.session?.get !== "function"
          || typeof api.client?.session?.form?.cancel !== "function") {
        record(actionGate, { serial: request.serial, action: request.action, blocked: "form-cancel-api-missing" })
        return
      }
      const info = await serverInfo()
      if (stopped(actionGate, request)) return
      if (!info || typeof info.pid !== "number" || info.pid !== request.corePID) {
        record(actionGate, { serial: request.serial, action: request.action, blocked: "wrong-core" })
        return
      }
      if (!await sessionAt(request.sessionID, request.location)) {
        record(actionGate, { serial: request.serial, action: request.action, blocked: "wrong-root-session" })
        return
      }
      try { await api.client.session.form.cancel({ sessionID: request.sessionID, formID: request.formID }) }
      catch { record(actionGate, { serial: request.serial, action: request.action, blocked: "form-cancel-refused" }); return }
      if (stopped(actionGate, request)) return
      record(actionGate, { serial: request.serial, action: request.action, blocked: null,
                           formID: request.formID, sessionID: request.sessionID })
      return
    }
    if (request.action === "rows") {
      // Read-only authoritative assistant rows from the core's message API. This
      // bypasses the TUI's limited message cache and never synthesizes a clock.
      if (typeof api.client?.server?.info !== "function" || typeof api.client?.session?.get !== "function"
          || typeof api.client?.message?.list !== "function") {
        record(actionGate, { serial: request.serial, action: request.action, blocked: "rows-api-missing" })
        return
      }
      const owned = await ownedIdentity(request.sessionID, request.location, request.corePID)
      if (stopped(actionGate, request)) return
      if (owned.blocked) {
        record(actionGate, { serial: request.serial, action: request.action, blocked: owned.blocked })
        return
      }
      const response = await api.client.message.list({
        sessionID: request.sessionID, limit: 200, order: "desc",
      })
      const wanted = new Set(Array.isArray(request.messageIDs) ? request.messageIDs : [])
      const messages = (response?.data ?? [])
        .filter(item => item && item.type === "assistant" && (wanted.size === 0 || wanted.has(item.id)))
        .map(item => ({
          id: item.id,
          type: item.type,
          created: item.time?.created ?? null,
          firstToken: item.time?.firstToken ?? null,
          streamed: item.time?.streamed ?? null,
          completed: item.time?.completed ?? null,
          output: item.tokens?.output ?? null,
          reasoning: item.tokens?.reasoning ?? null,
          agent: item.agent ?? null,
          providerID: item.model?.providerID ?? null,
          modelID: item.model?.id ?? null,
          variant: item.model?.variant ?? null,
        }))
      if (stopped(actionGate, request)) return
      record(actionGate, { serial: request.serial, action: request.action, blocked: null, messages })
      return
    }
    if (mode() !== "base") {
      record(actionGate, { serial: request.serial, action: request.action, blocked: "native-dialog-open" })
      return
    }
    if (typeof api.client?.server?.info !== "function" || typeof api.client?.session?.get !== "function") {
      record(actionGate, { serial: request.serial, action: request.action, blocked: "tui-client-missing" })
      return
    }
    const info = await serverInfo()
    if (stopped(actionGate, request)) return
    if (!info || typeof info.pid !== "number" || info.pid !== request.corePID) {
      record(actionGate, { serial: request.serial, action: request.action, blocked: "wrong-core" })
      return
    }
    if (!await sessionAt(request.rootSessionID, request.rootLocation)) {
      record(actionGate, { serial: request.serial, action: request.action, blocked: "wrong-root-session" })
      return
    }
    const bind = await bindRoot(request.rootSessionID, request.rootLocation)
    if (stopped(actionGate, request)) return
    if (bind) {
      record(actionGate, { serial: request.serial, action: request.action, blocked: bind })
      return
    }
    if (request.action !== "child") {
      record(actionGate, { serial: request.serial, action: request.action, blocked: "unknown-action" })
      return
    }
    if (typeof api.client.session.create !== "function" || typeof api.client.session.move !== "function"
        || typeof api.client.session.prompt !== "function" || typeof api.client.session.message?.get !== "function") {
      record(actionGate, { serial: request.serial, action: request.action, blocked: "child-api-missing" })
      return
    }
    // Each mutation below is preceded by the last awaited identity facts and then a
    // synchronous disposal/route/retained-identity/base-mode check with no awaited gap.
    const rootNow = await ownedIdentity(request.rootSessionID, request.rootLocation, request.corePID)
    if (stopped(actionGate, request)) return
    if (rootNow.blocked || (rootNow.value.parentID ?? null) !== null) {
      record(actionGate, { serial: request.serial, action: request.action, blocked: "root-route-unconfirmed" })
      return
    }
    if (!routeMatches(request.rootSessionID) || !baseMode()) {
      record(actionGate, { serial: request.serial, action: request.action, blocked: "root-route-unconfirmed",
                           mode: mode() })
      return
    }
    const child = await api.client.session.create({ parentID: request.rootSessionID, title: request.childTitle })
    if (stopped(actionGate, request)) return
    if (!child?.id || child.id === request.rootSessionID || child.parentID !== request.rootSessionID) {
      record(actionGate, { serial: request.serial, action: request.action, blocked: "child-parent-unconfirmed" })
      return
    }
    const beforeMove = await ownedIdentity(request.rootSessionID, request.rootLocation, request.corePID)
    const childBeforeMove = await sessionAt(child.id, request.rootLocation)
    if (stopped(actionGate, request)) return
    if (beforeMove.blocked || !childBeforeMove || childBeforeMove.parentID !== request.rootSessionID ||
        !routeMatches(request.rootSessionID) || !baseMode()) {
      record(actionGate, { serial: request.serial, action: request.action, blocked: "root-route-unconfirmed",
                           mode: mode() })
      return
    }
    await api.client.session.move({ sessionID: child.id, directory: request.secondDirectory })
    if (stopped(actionGate, request)) return
    if (!baseMode()) {
      record(actionGate, { serial: request.serial, action: request.action, blocked: "native-dialog-open",
                           mode: mode() })
      return
    }
    let moved = null
    const located = await waitFor(async () => {
      if (stopped(actionGate, request)) return false
      const value = await sessionAt(child.id, request.secondDirectory)
      if (!value || value.parentID !== request.rootSessionID) return false
      const after = await serverInfo()
      moved = after && after.pid === request.corePID ? value : null
      return moved !== null && baseMode()
    }, 30000)
    if (stopped(actionGate, request)) return
    if (!located) {
      record(actionGate, { serial: request.serial, action: request.action, blocked: "child-location-unconfirmed" })
      return
    }
    await api.data.session.sync(request.rootSessionID, { children: true })
    const family = api.data.session.family(request.rootSessionID)
    if (stopped(actionGate, request)) return
    if (!Array.isArray(family) || !family.includes(child.id)) {
      record(actionGate, { serial: request.serial, action: request.action, blocked: "child-family-unconfirmed" })
      return
    }
    api.ui.router.navigate({ type: "session", sessionID: child.id })
    const routed = await waitFor(() => routeMatches(child.id))
    if (stopped(actionGate, request)) return
    if (!routed) {
      record(actionGate, { serial: request.serial, action: request.action, blocked: "child-route-unconfirmed" })
      return
    }
    const beforePrompt = await ownedIdentity(child.id, request.secondDirectory, request.corePID,
                                            request.rootSessionID)
    if (stopped(actionGate, request)) return
    if (beforePrompt.blocked || !routeMatches(child.id) || !normalInputMode()) {
      record(actionGate, { serial: request.serial, action: request.action, blocked: "child-identity-changed",
                           parentID: beforePrompt.value?.parentID ?? null,
                           location: beforePrompt.value?.location?.directory ?? null,
                           corePID: beforePrompt.corePID ?? null, mode: mode() })
      return
    }
    const prompt = await api.client.session.prompt({
      sessionID: child.id,
      text: request.promptText,
      files: [{ uri: request.promptFileURI, name: "child-known.txt", mention: request.promptMention }],
    })
    if (stopped(actionGate, request)) return
    if (!prompt?.id || prompt.sessionID !== child.id) {
      record(actionGate, { serial: request.serial, action: request.action, blocked: "child-prompt-refused" })
      return
    }
    let message = null
    const evidence = await waitFor(async () => {
      const value = await api.client.session.message.get({ sessionID: child.id, messageID: prompt.id })
      const file = value?.files?.[0]
      if (!file || file.name !== "child-known.txt" || file.source?.type !== "uri" ||
          file.source.uri !== request.promptFileURI || file.mention?.start !== request.promptMention.start ||
          file.mention?.end !== request.promptMention.end) return false
      message = value
      return true
    }, 30000)
    if (stopped(actionGate, request)) return
    if (!evidence) {
      record(actionGate, { serial: request.serial, action: request.action, blocked: "child-message-unconfirmed" })
      return
    }
    api.ui.router.navigate({ type: "session", sessionID: request.rootSessionID })
    const returned = await waitFor(() => routeMatches(request.rootSessionID))
    const finalCore = await serverInfo()
    if (stopped(actionGate, request)) return
    if (!returned || !finalCore || finalCore.pid !== request.corePID || !normalInputMode()) {
      record(actionGate, { serial: request.serial, action: request.action, blocked: "root-route-unconfirmed" })
      return
    }
    record(actionGate, { serial: request.serial, action: request.action, blocked: null,
                         childID: child.id, parentID: moved.parentID, location: moved.location.directory,
                         family: family, userID: prompt.id,
                         file: { name: message.files[0].name, source: message.files[0].source,
                                 mention: message.files[0].mention },
                         route: api.ui.router.current(), tabs: tabs() })
  }
  const timer = setInterval(async () => {
    if (disposed || busy) return
    if (Date.now() > deadline) { finish(); return }
    const formRequest = read(formGate)
    const actionRequest = read(actionGate)
    if ((formRequest && (formRequest.invalid || (typeof formRequest.serial === "number" && !handled.has("f" + formRequest.serial)))) ||
        (actionRequest && (actionRequest.invalid || (typeof actionRequest.serial === "number" && !handled.has("a" + actionRequest.serial))))) {
      busy = true
      try {
        if (formRequest?.invalid) { finish(); record(formGate, { blocked: "invalid-private-gate" }) }
        if (actionRequest?.invalid) { finish(); record(actionGate, { blocked: "invalid-private-gate" }) }
        if (formRequest && !formRequest.invalid && typeof formRequest.serial === "number" && !handled.has("f" + formRequest.serial)) {
          if (String(formRequest.terminal ?? "").toUpperCase() !== terminal.toUpperCase()) {
            handled.add("f" + formRequest.serial)
            record(formGate, { serial: formRequest.serial, variant: formRequest.variant, blocked: "wrong-terminal" })
          } else {
            handled.add("f" + formRequest.serial)
            await form(formRequest)
          }
        }
        if (actionRequest && !actionRequest.invalid && typeof actionRequest.serial === "number" && !handled.has("a" + actionRequest.serial)) {
          if (String(actionRequest.terminal ?? "").toUpperCase() !== terminal.toUpperCase()) {
            handled.add("a" + actionRequest.serial)
            record(actionGate, { serial: actionRequest.serial, action: actionRequest.action, blocked: "wrong-terminal" })
          } else {
            handled.add("a" + actionRequest.serial)
            await action(actionRequest)
          }
        }
      } catch { record(formGate, { blocked: "driver-failure" }); record(actionGate, { blocked: "driver-failure" }) }
      finally { busy = false }
    }
  }, 50)
  timer.unref?.()
  return finish
}
export default { id: "muxhaven.disposable.form", setup: start }
'''


def prepare_form_driver(base):
    """Generates the disposable TUI producer and returns its TUI config environment."""
    gates = base / 'form-gates'
    gates.mkdir(mode=0o700, exist_ok=True)
    actions = base / 'tui-gates'
    actions.mkdir(mode=0o700, exist_ok=True)
    driver = base / 'form-driver'
    driver.mkdir(mode=0o700, exist_ok=True)
    source = (FORM_DRIVER.replace('__GATES__', json.dumps(str(gates)))
              .replace('__ACTIONS__', json.dumps(str(actions)))
              .replace('__SUPPORTED__', json.dumps(FORM_SUPPORTED_FIELDS))
              .replace('__UNSUPPORTED__', json.dumps(FORM_UNSUPPORTED_FIELDS)))
    file = driver / 'tui.js'
    if not file.exists():
        write_private(file, source.encode())
    return {'OPENCODE_CLI_CONFIG_CONTENT': json.dumps({
        'plugins': [driver.as_uri()],
        'tabs': {'mode': 'on', 'layout': 'horizontal'},
    })}


def form_gate_path(base, terminal):
    return Path(base) / 'form-gates' / (str(uuid.UUID(terminal)).upper() + '.json')


def tui_gate_path(base, terminal):
    return Path(base) / 'tui-gates' / (str(uuid.UUID(terminal)).upper() + '.json')


def write_form_gate(base, terminal, session_id, location, core_pid, variant, serial=1):
    """Publishes the private gate only for a complete, owned identity."""
    if not session_id or not location:
        raise ValueError('form gate requires the Host-observed session and location')
    if not isinstance(core_pid, int) or core_pid <= 0:
        raise ValueError('form gate requires the owned core process identity')
    if variant not in ('supported', 'unsupported'):
        raise ValueError('form gate requires a supported or unsupported variant')
    gate = form_gate_path(base, terminal)
    # The gate is overwritten per form request; the driver tracks the serial, so a second
    # supported/unsupported request reuses the same terminal-bound path.
    write_private_atomic(gate, json.dumps({'serial': serial, 'terminal': str(terminal),
                                           'sessionID': session_id, 'location': location,
                                           'corePID': core_pid, 'variant': variant}).encode())
    return gate


def read_form_result(base, terminal):
    try:
        return json.loads(Path(str(form_gate_path(base, terminal)) + '.result').read_text())
    except (OSError, ValueError):
        return None


def write_tui_gate(base, terminal, request):
    """Publishes one serialized private action for the owned TUI producer."""
    if not isinstance(request, dict) or not isinstance(request.get('serial'), int):
        raise ValueError('TUI gate requires a serialized request')
    gate = tui_gate_path(base, terminal)
    write_private_atomic(gate, json.dumps(request).encode())
    return gate


def read_tui_result(base, terminal):
    try:
        return json.loads(Path(str(tui_gate_path(base, terminal)) + '.result').read_text())
    except (OSError, ValueError):
        return None


def owned_core_pid(family):
    """The single `serve --stdio` core in an owned Host process family, or None."""
    cores = [pid for pid, command in family.items() if shared().is_stdio_core(command)]
    return cores[0] if len(cores) == 1 else None


# --- 2.4 authoritative time and rate ------------------------------------------------------------
#
# 2.4 records request dispatch (`created`), first streamed output (`firstToken`)
# and the response-body boundary (`streamed`) on the assistant message row.
# Upstream tokensPerSecond uses `streamed - (firstToken ?? created)` for both
# running and completed turns. The gate reads those rows from the disposable
# TUI's client so a fixture never forges an OpenCode time or SSE event.

RATE_FIRST_TOKEN_MINIMUM_MS = 500


def authoritative_assistant_rows(rows):
    """Keep the typed assistant time/token facts a 2.4 client read returned."""
    if not isinstance(rows, list) or not rows:
        raise AssertionError('authoritative message rows are missing')
    kept = []
    for row in rows:
        if not isinstance(row, dict) or row.get('type') != 'assistant':
            raise AssertionError('authoritative message row is not a typed assistant')
        for key in ('created', 'firstToken', 'streamed'):
            value = row.get(key)
            if value is not None and not isinstance(value, (int, float)):
                raise AssertionError(f'authoritative assistant {key} is not numeric')
        for key in ('output', 'reasoning'):
            value = row.get(key)
            if value is not None and (not isinstance(value, int) or isinstance(value, bool)):
                raise AssertionError(f'authoritative assistant {key} is not an integer')
        kept.append(row)
    return kept


def row_rate(rows):
    """The official 2.4 turn rate, or None while any step lacks a streamed body.

    Each step is weighted by its provider-active duration, never by a mean of
    step rates. `firstToken` is used when present; 2.2-style rows without it
    keep counting from request dispatch.
    """
    rows = authoritative_assistant_rows(rows)
    durations = []
    for row in rows:
        streamed = row.get('streamed')
        if streamed is None:
            return None
        start = row.get('firstToken') if row.get('firstToken') is not None else row.get('created')
        if start is None:
            return None
        durations.append(max(0, streamed - start))
    token_total = 0
    for row in rows:
        for key in ('output', 'reasoning'):
            value = row.get(key)
            if value is not None:
                token_total += value
    duration_total = sum(durations)
    if token_total <= 0 or duration_total <= 0:
        return None
    return token_total / (duration_total / 1000)


def first_token_is_distinct(rows, minimum_ms=RATE_FIRST_TOKEN_MINIMUM_MS):
    """Prove a real pre-output delay was recorded, never a synthesized timestamp."""
    rows = authoritative_assistant_rows(rows)
    for row in rows:
        created, first, streamed = row.get('created'), row.get('firstToken'), row.get('streamed')
        if None in (created, first, streamed):
            continue
        if first - created >= minimum_ms and streamed >= first:
            return True
    return False


def assistant_message_text(entries, message_id):
    """The latest typed text carried by exactly one message, or None.

    Retry evidence binds text to a message identity. A first post-output assistant
    keeps its truncated partial while only the new row carries the final reply.
    """
    if not isinstance(message_id, str) or not message_id:
        return None
    for entry in reversed(entries):
        if not isinstance(entry, dict) or entry.get('messageID') != message_id:
            continue
        kind = entry.get('kind')
        if not isinstance(kind, dict) or set(kind) != {'text'}:
            continue
        payload = kind['text']
        text = payload.get('_0') if isinstance(payload, dict) else None
        if isinstance(text, str):
            return text
    return None


def retry_before_evidence(messages, entries):
    """The single pre-output retry assistant is terminal with the expected reply."""
    assistants = [message for message in messages
                  if isinstance(message, dict) and message.get('kind') == 'assistant']
    if len(assistants) != 1:
        return None
    assistant = assistants[0]
    if assistant.get('assistantCompleted') is None:
        return None
    if assistant_message_text(entries, assistant.get('id')) != RETRY_FINAL_REPLY:
        return None
    return assistant


def retry_after_evidence(messages, entries):
    """The failed post-output row and the new successful retry row, both terminal.

    The first row's truncated partial is never final turn text, and the expected
    reply must be carried by the second, distinct assistant row. Both facts must
    already publish terminal completion so a failed retry cannot satisfy the wait.
    """
    assistants = [message for message in messages
                  if isinstance(message, dict) and message.get('kind') == 'assistant']
    if len(assistants) != 2:
        return None
    failed, successful = assistants
    if failed.get('id') == successful.get('id'):
        return None
    if failed.get('assistantCompleted') is None or successful.get('assistantCompleted') is None:
        return None
    if assistant_message_text(entries, failed.get('id')) != RETRY_PARTIAL_REPLY:
        return None
    if assistant_message_text(entries, successful.get('id')) != RETRY_FINAL_REPLY:
        return None
    return failed, successful


def expect_rate(actual, expected, what):
    """Compare one Host-published rate option to the authoritative-row expectation."""
    if expected is None:
        if actual is not None:
            raise AssertionError(f'{what}: expected no rate, got {actual!r}')
        return
    if not isinstance(actual, (int, float)) or isinstance(actual, bool):
        raise AssertionError(f'{what}: expected {expected!r}, got {actual!r}')
    if not math.isclose(actual, expected, rel_tol=1e-9, abs_tol=0.01):
        raise AssertionError(f'{what}: {actual!r} != authoritative {expected!r}')


def expect_positive_rate(actual, expected, what):
    """A completed 2.4 turn needs a finite positive rate from both evidence paths.

    `row_rate` returns None while any step lacks a streamed body, and the footer
    omits a running rate. Comparing those absences used to pass without proving
    the deliberate streamed fixture, so a completed-turn check requires both.
    """
    if (not isinstance(expected, (int, float)) or isinstance(expected, bool)
            or not math.isfinite(expected) or expected <= 0):
        raise AssertionError(
            f'{what}: authoritative row rate is not finite and positive: {expected!r}')
    if (not isinstance(actual, (int, float)) or isinstance(actual, bool)
            or not math.isfinite(actual) or actual <= 0):
        raise AssertionError(f'{what}: Host rate is not finite and positive: {actual!r}')
    if not math.isclose(actual, expected, rel_tol=1e-9, abs_tol=0.01):
        raise AssertionError(f'{what}: {actual!r} != authoritative {expected!r}')


def _fnv(namespace):
    hashed = 14695981039346656037
    for byte in namespace.encode():
        hashed = ((hashed ^ byte) * 1099511628211) & ((1 << 64) - 1)
    return hashed


class ScenarioRunner:
    """Scenarios observe production facts only; each wait is scoped to the current turn."""

    def __init__(self, client, base, report, *, host_pid=None, environment=None,
                 runtime_version=NATIVE_VERSION):
        self.client = client
        self.base = base
        self.report = report
        self.runtime_version = runtime_version
        self.is_24 = runtime_version.startswith('2.4.')
        self.config = base / 'selected.json'
        self.project = base / 'project'
        self.second = base / 'project-second'
        self.second.mkdir(mode=0o700, exist_ok=True)
        self.root = None
        self.attachment = None
        self.host_pid = host_pid
        self.environment = environment or {}
        self.form_terminal = None
        self.form_serial = 0
        self.tui_serial = 0
        self.tool_attachment = None

    # -- wire ---------------------------------------------------------------------------------
    def create(self, directory):
        configuration = {'id': str(uuid.uuid4()), 'name': 'Fixture', 'path': str(self.config)}
        session = self.client.create_conversation(conversation_request(directory, configuration))
        terminal = raw_value(session['id'])
        attachment, controlling = self.client.attach_conversation(terminal)
        if not controlling:
            self.client.call('takeControl', {'_0': terminal_identifier(terminal),
                                              '_1': attachment})
        self.root, self.attachment = terminal, attachment
        self.wait(lambda: self.state().get('bottom') is not None, 'initial conversation snapshot')
        return terminal, attachment, session

    def use(self, terminal, attachment):
        self.root, self.attachment = raw_value(terminal), attachment
        return self

    def state(self):
        return self.client.view(self.attachment).state

    def bottom(self):
        return self.state().get('bottom') or {}

    def entries(self):
        return self.state().get('entries') or []

    def messages(self):
        return self.state().get('messages') or []

    def footers(self):
        return self.state().get('replyFooters') or []

    def session_id(self):
        return raw_value(self.state().get('sessionID'))

    def act(self, action):
        self.client.conversation_action(self.root, self.attachment, action)

    def wait(self, predicate, what, timeout=45):
        """Pump real Host frames while a predicate waits; decode/sequence faults propagate."""
        end = time.monotonic() + timeout
        while True:
            try:
                value = predicate()
                if value:
                    return value
            except (KeyError, IndexError, TypeError):
                pass
            remaining = end - time.monotonic()
            if remaining <= 0:
                break
            self.client.pump(min(.2, remaining))
        try:
            value = predicate()
            if value:
                return value
        except (KeyError, IndexError, TypeError):
            pass
        raise AssertionError(f'{what} did not appear')

    def wait_turn_idle(self, what, baseline=None):
        """Force an explicit refresh until the Host clears the running turn."""
        try:
            self.wait_refreshed(lambda: self.state().get('currentTurn') is None, what)
        except AssertionError:
            messages = self.messages_since(baseline) if baseline is not None else self.messages()
            raise AssertionError(
                f'{what}: currentTurn={self.state().get("currentTurn")!r} '
                f'messages={[m.get("id") + ":" + str(m.get("kind")) for m in messages]} '
                f'bottom.running={self.bottom().get("running")}'
            ) from None

    def wait_absent(self, predicate, what, timeout=45):
        """Success means the request fact cleared: predicate false, not simply truthy."""
        end = time.monotonic() + timeout
        while True:
            try:
                if not predicate():
                    return
            except (KeyError, IndexError, TypeError):
                return
            remaining = end - time.monotonic()
            if remaining <= 0:
                break
            self.client.pump(min(.2, remaining))
        try:
            if not predicate():
                return
        except (KeyError, IndexError, TypeError):
            return
        raise AssertionError(f'{what} did not clear')

    def marker(self, name):
        return (self.base / name).is_file()

    def wait_no_marker(self, name, what):
        if self.marker(name):
            raise Blocked(what)

    def refresh(self):
        """Explicit public refresh; recovers provider-authored idle facts for copy/footer bounds."""
        session = self.session_id()
        generation = self.state().get('selectionGeneration')
        if not session or generation is None:
            raise Blocked('refresh requires a selected session and generation')
        self.act({'refresh': {'sessionID': harness_identifier(session),
                              'selectionGeneration': generation}})

    def wait_refreshed(self, predicate, what, timeout=45):
        end = time.monotonic() + timeout
        while True:
            self.refresh()
            remaining = end - time.monotonic()
            if remaining <= 0:
                break
            try:
                return self.wait(predicate, what, min(15, remaining))
            except AssertionError:
                if time.monotonic() >= end:
                    break
        raise AssertionError(f'{what} did not appear after explicit refresh')

    def wait_absent_refreshed(self, predicate, what, timeout=45):
        end = time.monotonic() + timeout
        while True:
            self.refresh()
            remaining = end - time.monotonic()
            if remaining <= 0:
                break
            try:
                self.wait_absent(predicate, what, min(15, remaining))
                return
            except AssertionError:
                if time.monotonic() >= end:
                    break
        raise AssertionError(f'{what} did not clear after explicit refresh')

    def turn_text(self, baseline):
        ids = {message.get('id') for message in self.messages_since(baseline)
               if message.get('kind') == 'assistant'}
        for entry in reversed(self.text_entries()):
            if entry.get('messageID') in ids:
                payload = entry['kind']['text']
                return payload['_0'] if isinstance(payload, dict) else None
        return None

    # -- TUI form producer --------------------------------------------------------------------
    def form_terminal_id(self):
        return str(uuid.UUID(raw_value(self.form_terminal)))

    def setup_form_tui(self):
        """Creates the disposable TUI that runs the verified full-client form producer.
        It is launched by the same Host, HOME/XDG, config and runtime as the conversation."""
        if self.form_terminal is not None:
            return self.form_terminal
        if not self.environment:
            raise Blocked('the form TUI requires the disposable launch environment')
        spec = {'executable': '/bin/zsh', 'arguments': [],
                'environment': {**self.environment, **prepare_form_driver(self.base)},
                'workingDirectory': str(self.project), 'title': 'Disposable form producer',
                'harness': 'shell', 'columns': 100, 'rows': 30,
                'directHarnessStartup': True, 'shellIntegrationEnabled': False,
                'openCodeConfiguration': {'id': str(uuid.uuid4()), 'name': 'Fixture',
                                          'path': str(self.config)},
                'startup': {'harness': 'opencode'}}
        created = self.client._session_value('create', self.client.call('create', {'_0': spec}))
        terminal = raw_value(created['id'])

        def ready():
            row = self.client.row(terminal)
            status = (row or {}).get('activity', {}).get('status', {})
            if (status.get('evidence', {}).get('source') == 'openCodeTUI'
                    and status.get('monitoring') == 'live'):
                return terminal
            return None
        self.form_terminal = self.wait(ready, 'form producer TUI binding', 45)
        return self.form_terminal

    def wait_form_request(self, variant):
        path = self.base / ('form-request-' + variant + '.json')

        def request():
            try:
                return json.loads(path.read_text())
            except (OSError, ValueError):
                return None
        value = self.wait(request, 'fixture form tool request', 30)
        if raw_value(value.get('sessionID')) != self.session_id():
            raise AssertionError('fixture form tool ran outside the Host-observed session')
        return value

    def wait_form_producer(self, variant):
        terminal = self.setup_form_tui()
        if self.host_pid is None:
            raise Blocked('the form producer cannot be proven owned by a disposable Host')
        core = self.owned_core()
        session = self.session_id()
        location = (self.state().get('location') or {}).get('directory')
        if not session or not location:
            raise Blocked('the Host-observed conversation session or location is unavailable')
        self.form_serial += 1
        serial = self.form_serial
        write_form_gate(self.base, self.form_terminal_id(), session, location, core, variant, serial)

        def current():
            value = read_form_result(self.base, self.form_terminal_id())
            return value if value and value.get('serial') == serial else None
        result = self.wait(current, f'{variant} form producer result', 45)
        if not result or result.get('blocked'):
            raise Blocked(f'TUI form producer refused: {(result or {}).get("blocked", "no result")}')
        return result

    def authoritative_rows(self, message_ids):
        """Read the 2.4 assistant rows for exact message IDs from the owned TUI client."""
        if self.host_pid is None:
            raise Blocked('the row observer cannot be proven owned by a disposable Host')
        session = self.session_id()
        location = (self.state().get('location') or {}).get('directory')
        if not session or not location:
            raise Blocked('the Host-observed conversation session or location is unavailable')
        result = self.tui_action({
            'action': 'rows', 'sessionID': session, 'location': location,
            'messageIDs': list(message_ids),
        }, 'authoritative 2.4 message rows', 45, terminal=self.setup_form_tui())
        rows = result.get('messages')
        if not isinstance(rows, list) or not rows:
            raise AssertionError('authoritative 2.4 message rows are missing')
        return rows

    # -- evidence -----------------------------------------------------------------------------
    @staticmethod
    def kind(entry):
        kind = entry.get('kind')
        if isinstance(kind, dict) and len(kind) == 1:
            return next(iter(kind))
        return None

    def tool_rows(self):
        return tool_rows(self.entries())

    def completed_tools(self):
        return [(entry, tool) for entry, tool in self.tool_rows()
                if tool.get('state') == 'completed']

    def text_entries(self):
        return [entry for entry in self.entries() if self.kind(entry) == 'text']

    def last_text(self):
        rows = self.text_entries()
        if not rows:
            return None
        payload = rows[-1]['kind']['text']
        return payload['_0'] if isinstance(payload, dict) else None

    def turn_baseline(self):
        """Snapshot current message and tool identities so later waits exclude history."""
        return {'messages': {message.get('id') for message in self.messages()},
                'footers': {footer.get('boundaryMessageID') for footer in self.footers()},
                'tools': {tool.get('toolID') for _, tool in self.tool_rows()
                          if tool.get('toolID')},
                'turnOutcome': (turn_result(self.status()) or {}).get('outcome')}

    def status(self):
        """The Host-published activity status for this record, never the conversation view."""
        return (self.client.row(self.root) or {}).get('activity', {}).get('status') or {}

    def footers_since(self, baseline):
        return footers_since(self.footers(), baseline['footers'])

    def messages_since(self, baseline):
        return messages_since(self.messages(), baseline['messages'])

    def observed_interruptions_since(self, baseline):
        """Interrupted footer boundaries observed by any attachment, excluding the baseline."""
        boundaries = set(baseline['footers'])
        seen = []
        for view in self.client.views.values():
            for boundary in view.observed_interruptions:
                if boundary not in boundaries and boundary not in seen:
                    seen.append(boundary)
        return seen

    def reply_text(self, through=None):
        """The Core reply copy rule over the public facts (assistant text or completed compaction)."""
        if self.state().get('genericOmissionBlocksCopy'):
            return None
        messages = self.messages()
        if not messages:
            return None
        if through is not None:
            index = next((i for i, message in enumerate(messages) if message.get('id') == through), None)
            if index is None:
                return None
            boundary = index
        else:
            boundary = len(messages) - 1
        upper = boundary + 1
        reverted = self.state().get('revertedAt')
        if reverted is not None:
            index = next((i for i, message in enumerate(messages) if message.get('id') == reverted), None)
            if index is None:
                return None
            upper = min(upper, index)
        for message in reversed(messages[:upper]):
            if message.get('kind') == 'assistant':
                parts = [entry['kind']['text']['_0'] for entry in self.entries()
                         if entry.get('messageID') == message.get('id') and self.kind(entry) == 'text']
                return '\n'.join(parts).strip()
            if message.get('kind') == 'compaction':
                compaction = message.get('compaction') or {}
                if set(compaction) == {'completed'}:
                    payload = compaction['completed']
                    text = (payload.get('summary') if isinstance(payload, dict) else None) or ''
                    if text.strip():
                        return text.strip()
        return None

    # -- switch/attachment helpers ------------------------------------------------------------
    def current_owner(self):
        """The real attachment this client currently owns; a PTY attach replaces it."""
        return self.tool_attachment or self.attachment

    def reattach_conversation(self):
        attachment, controlling = self.client.attach_conversation(self.root)
        if not controlling:
            self.client.call('takeControl', {'_0': terminal_identifier(self.root),
                                              '_1': attachment})
        self.attachment = attachment
        return attachment

    def wait_attachment_snapshot(self, attachment):
        def ready():
            view = self.client.view(attachment)
            return view.state.get('bottom')
        self.wait(ready, 'attachment snapshot', 30)
        return attachment

    def conversation_tabs(self):
        row = self.client.row(self.root) or {}
        return ([raw_harness(item) for item in row.get('openCodeConversationTabs') or []],
                raw_harness(row.get('openCodeConversationSelected')))

    def owned_core(self):
        return self.owned_core_identity()[0]

    def owned_core_identity(self):
        if self.host_pid is None:
            raise Blocked('the producer cannot be proven owned by a disposable Host')
        family = shared().process_family(self.host_pid)
        core = owned_core_pid(family)
        if core is None:
            raise Blocked('the owned Host family does not expose exactly one serve --stdio core')
        return core, family[core].start

    def tui_action(self, request, what, timeout=60, terminal=None):
        terminal = terminal or self.root
        self.tui_serial += 1
        serial = self.tui_serial
        gate = {**request, 'serial': serial, 'terminal': terminal, 'corePID': self.owned_core()}
        write_tui_gate(self.base, terminal, gate)

        def current():
            value = read_tui_result(self.base, terminal)
            return value if value and value.get('serial') == serial else None
        result = self.wait(current, what, timeout)
        if result.get('blocked'):
            raise Blocked(f'{what}: {result["blocked"]}')
        return result

    def select_child_session(self, child):
        """Select a TUI-discovered child after the owned family proof, never a foreign id."""
        end = time.monotonic() + 20
        while time.monotonic() < end:
            try:
                self.act(show_session_action(child))
                return
            except WireError as error:
                if 'foreignSession' not in str(error):
                    raise
                time.sleep(.1)
        raise AssertionError('child family was not discoverable by the conversation surface')

    def switch_to_tui(self, draft):
        """GUI -> TUI on the same record. The controller attachment supplies the tuple UUID."""
        controller = self.current_owner()
        operation = str(uuid.uuid4()).upper()
        switched = self.client.switch_surface(self.root, 'tui', controller, draft, identity=operation)
        tui = raw_value(switched['id'])
        if switched.get('surface') is not None:
            raise Blocked('switchSurface did not create a TUI surface')
        self.tool_attachment, controlling = self.client.attach_pty(tui)
        if not controlling:
            raise Blocked('the switched TUI attachment is read-only')
        self.root = tui
        return tui

    def switch_to_conversation(self):
        """TUI -> GUI on the same record; the TUI attachment is the current controller."""
        def tab_state_ready():
            row = self.client.row(self.root) or {}
            snapshot = (row.get('openCodeNativeTabs') or {}).get('snapshot') or {}
            return snapshot.get('complete') is True
        self.wait(tab_state_ready, 'TUI tab state ready', 30)
        controller = self.current_owner()
        operation = str(uuid.uuid4()).upper()
        switched = self.client.switch_surface(self.root, 'conversation', controller, None,
                                              identity=operation)
        conversation = raw_value(switched['id'])
        if switched.get('surface') != 'conversation':
            raise AssertionError('switch did not return to the conversation surface')
        self.root = conversation
        self.tool_attachment = None
        return self.reattach_conversation()

    def select_conversation_root(self, target):
        """Select a durable root through the GUI tab RPC, never a TUI roundtrip."""
        terminal, attachment = self.root, self.attachment

        def current():
            row = self.client.row(terminal)
            row = row if isinstance(row, dict) else {}
            state = row.get('openCodeNativeTabs')
            state = state if isinstance(state, dict) else {}
            snapshot = state.get('snapshot')
            snapshot = snapshot if isinstance(snapshot, dict) else {}
            selected = raw_harness(row.get('openCodeConversationSelected'))
            tabs = [raw_harness(item) for item in snapshot.get('tabs') or []]
            if (snapshot.get('complete') is not True or state.get('controlsAvailable') is not True
                    or not selected or selected not in tabs
                    or raw_harness(snapshot.get('route')) != selected):
                return None
            return row
        row = self.wait(current, 'current GUI conversation tab state', 30)
        fence = conversation_tab_select_fence(row, terminal, attachment,
                                              self.client.attachments.get(terminal), target)
        self.client.select_tab(terminal, attachment, fence['bridgeID'],
                               fence['layoutGeneration'], target)
        return terminal, attachment

    # -- scenarios ----------------------------------------------------------------------------
    def setup_root(self):
        self.root, self.attachment, session = self.create(self.project)
        if session.get('surface') != 'conversation':
            raise Blocked('Host did not create a conversation surface')
        if raw_value(session.get('id')) != self.root:
            raise AssertionError('conversation create identity does not match its snapshot')
        if raw_value(session.get('openCodeConversationSelected')) is not None:
            raise AssertionError('a fresh Home conversation must not select a provider session')
        if session.get('openCodeConversationTabs') not in (None, []):
            raise AssertionError('a fresh Home conversation must not carry provider tabs')
        location = self.state().get('location') or {}
        if not str(location.get('directory', '')).endswith('project'):
            raise AssertionError('conversation location was not the explicit project')
        if self.session_id() is not None:
            # Creation alone never proves a provider root. The first send owns that binding.
            raise AssertionError('fresh Home conversation selected a provider session before its first send')
        self.home_identity = {'terminal': self.root, 'attachment': self.attachment,
                              'location': location.get('directory')}
        self.report.scenarios.append(ScenarioResult('create', 'pass'))

    def scenario_send(self):
        baseline = self.turn_baseline()
        if self.session_id() is not None:
            raise AssertionError('first send started with a preexisting provider session')
        self.act(send_action('case:send'))

        def admitted():
            session = self.session_id()
            if not session:
                return None
            user = next((message for message in self.messages_since(baseline)
                         if message.get('kind') == 'user'), None)
            return (session, user) if user is not None else None
        session, user = self.wait(admitted, 'first admitted user and provider root', 45)
        if not session:
            raise AssertionError('send did not admit a new provider root')
        if user.get('id') in baseline['messages']:
            raise AssertionError('send reused a historical user message')
        self.wait(lambda: raw_harness((self.client.row(self.root) or {})
                                      .get('openCodeConversationSelected')) == session,
                  'Host published the selected provider root', 30)
        text = self.wait(lambda: self.turn_text(baseline), 'assistant text')
        if not isinstance(text, str) or not text:
            raise AssertionError('send turn has no assistant text')
        if not self.reply_text():
            raise AssertionError('reply copy returned no assistant text')
        if self.is_24:
            self.assert_retry_24()
            self.assert_rate_24()
        self.report.scenarios.append(ScenarioResult('send', 'pass'))

    def assert_rate_24(self):
        """A fresh current turn has no running rate before its first output."""
        for name in ('rate-waiting', 'rate-go'):
            try:
                (self.base / name).unlink()
            except FileNotFoundError:
                pass
        baseline = self.turn_baseline()
        self.act(send_action('case:rate'))
        self.wait(lambda: (self.base / 'rate-waiting').is_file(),
                  '2.4 held rate step', 45)
        try:
            def unstreamed_current_turn():
                messages = self.messages_since(baseline)
                if not any(message.get('kind') == 'user' for message in messages):
                    return None
                turn = self.state().get('currentTurn')
                if turn is None or (turn.get('line') or {}).get('tokensPerSecond') is not None:
                    return None
                return turn
            current_turn = self.wait_refreshed(
                unstreamed_current_turn, '2.4 unstreamed current turn', 45)
            expect_rate((current_turn.get('line') or {}).get('tokensPerSecond'), None,
                        '2.4 running rate for an unstreamed current step')
        finally:
            try:
                (self.base / 'rate-go').unlink()
            except FileNotFoundError:
                pass
            write_private(self.base / 'rate-go', b'release')
        self.wait(lambda: self.turn_text(baseline), '2.4 rate final text', 60)
        self.wait_turn_idle('2.4 rate turn idle', baseline)
        rows = [row for row in self.authoritative_rows([])
                if row.get('id') not in baseline['messages']]
        if not first_token_is_distinct(rows):
            raise AssertionError('2.4 rate firstToken was not measurably after request creation')
        footer = self.wait_refreshed(
            lambda: next((item for item in self.footers_since(baseline)), None),
            '2.4 rate footer', 60)
        expect_positive_rate((footer.get('line') or {}).get('tokensPerSecond'), row_rate(rows),
                             '2.4 completed rate')

    def assert_retry_24(self):
        """Pre-output retry keeps one row; post-output retry must allocate a new one."""
        for case in ('retry-before', 'retry-after'):
            try:
                (self.base / f'{case}-attempts').unlink()
            except FileNotFoundError:
                pass
        baseline = self.turn_baseline()
        self.act(send_action('case:retry-before'))
        assistant = self.wait_refreshed(
            lambda: retry_before_evidence(self.messages_since(baseline), self.entries()),
            'pre-output retry final terminal row', 60)
        if any(message.get('kind') == 'synthetic' for message in self.messages_since(baseline)):
            raise AssertionError('pre-output retry invented a synthetic continuation')
        rows = self.authoritative_rows([assistant['id']])
        if len(rows) != 1 or rows[0].get('id') != assistant['id'] \
                or rows[0].get('completed') is None:
            raise AssertionError('pre-output retry did not settle the same terminal assistant row')

        baseline = self.turn_baseline()
        self.act(send_action('case:retry-after'))
        failed, successful = self.wait_refreshed(
            lambda: retry_after_evidence(self.messages_since(baseline), self.entries()),
            'post-output retry final terminal rows', 60)
        if any(message.get('kind') == 'synthetic' for message in self.messages_since(baseline)):
            raise AssertionError('post-output retry invented a synthetic continuation')
        rows = self.authoritative_rows([failed['id'], successful['id']])
        if (len(rows) != 2 or {row.get('id') for row in rows} != {failed['id'], successful['id']}
                or any(row.get('completed') is None for row in rows)):
            raise AssertionError('post-output retry rows were not the two terminal assistant rows')
        self.wait_turn_idle('post-output retry turn idle', baseline)
        if self.state().get('currentTurn') is not None:
            raise AssertionError('post-output retry left a running turn')
        footer = self.wait_refreshed(lambda: next((item for item in self.footers_since(baseline)), None),
                                     'post-output retry footer', 60)
        if footer.get('interrupted'):
            raise AssertionError('post-output retry was marked as a user interrupt')

    def scenario_tool(self):
        baseline = self.turn_baseline()
        self.act(send_action('case:tool'))
        rows = self.wait(lambda: completed_tools_since(self.entries(), baseline['tools']),
                         'current turn completed tool')
        entry, tool = rows[-1]
        detail = self.client.tool_detail(self.root, self.session_id(), entry['messageID'],
                                         tool['toolID'])
        input_text = detail.get('input') if isinstance(detail, dict) else None
        # The input carries the same marker as the output; assert it separately so the
        # typed provider content is what proves the shell result.
        if not isinstance(input_text, str) or 'printf fixture-tool-output' not in input_text:
            raise AssertionError('tool detail input does not carry the executed command')
        if not tool_detail_output(detail, 'fixture-tool-output'):
            raise AssertionError('tool detail has no typed text output evidence')
        self.wait(lambda: self.turn_text(baseline), 'tool turn assistant text', 30)
        if not self.reply_text():
            raise AssertionError('tool turn did not conclude with a copyable reply')
        if self.is_24:
            # A terminal durable tool failure is typed, not completed or running.
            failure_baseline = self.turn_baseline()
            self.act(send_action('case:tool-fail'))
            self.wait(lambda: self.turn_text(failure_baseline), 'tool failure turn text', 60)
            failed = next(((entry, tool) for entry, tool in self.tool_rows()
                           if tool.get('state') == 'failed'
                           and tool.get('toolID') not in failure_baseline['tools']), None)
            if failed is None:
                raise AssertionError('2.4 fixture tool failure was not a typed failed row')
            detail = self.client.tool_detail(self.root, self.session_id(), failed[0]['messageID'],
                                             failed[1]['toolID'])
            if not isinstance(detail, dict) or not isinstance(detail.get('error'), str) \
                    or not detail['error'].strip():
                raise AssertionError('2.4 failed tool detail has no typed error')
            if any(tool.get('state') == 'running' for _, tool in self.tool_rows()
                   if tool.get('toolID') not in failure_baseline['tools']):
                raise AssertionError('2.4 terminal tool failure leaked a running row')
            self.wait_turn_idle('tool failure turn settled', failure_baseline)
            # A terminal replay must not resurrect progress on the failed row or
            # attach it to another assistant/part.
            self.refresh()
            self.wait_turn_idle('tool failure replay settled', failure_baseline)
            current_assistants = {message.get('id') for message in self.messages_since(failure_baseline)
                                  if message.get('kind') == 'assistant'}
            for entry, tool in self.tool_rows():
                if (tool.get('toolID') not in failure_baseline['tools']
                        and entry.get('messageID') not in current_assistants):
                    raise AssertionError('2.4 tool row leaked across an assistant/part boundary')
                if tool.get('state') == 'running':
                    raise AssertionError('2.4 terminal replay resurrected a running tool')
        self.report.scenarios.append(ScenarioResult('tool', 'pass'))

    def scenario_permission(self):
        baseline = self.turn_baseline()
        self.act(send_action('case:permission'))
        try:
            permission = self.wait(lambda: self.bottom().get('permission'),
                                   'pending permission', 30)
        except AssertionError:
            self.wait_no_marker('fixture-tools-missing', 'fixture server plugin tools are not loaded')
            self.wait_no_marker('permission-api-missing', 'actual native permission producer unavailable')
            raise
        if not permission.get('id'):
            raise AssertionError('pending permission has no request identity')
        self.act(reply_permission_action(permission['id'], 'once'))
        self.wait_absent(lambda: self.bottom().get('permission'), 'permission reply')
        self.wait(lambda: permission_completion(self.entries(), permission, baseline['tools']),
                  'current permission tool completion')
        self.report.scenarios.append(ScenarioResult('permission', 'pass'))

    def scenario_supported_form(self):
        baseline = self.turn_baseline()
        self.act(send_action('case:form-supported'))
        try:
            self.wait_form_request('supported')
        except AssertionError:
            self.wait_no_marker('fixture-tools-missing', 'fixture server plugin tools are not loaded')
            raise
        self.wait_form_producer('supported')
        try:
            form = self.wait(lambda: self.bottom().get('form'), 'pending supported form', 30)
        except AssertionError:
            self.wait_no_marker('fixture-tools-missing', 'fixture server plugin tools are not loaded')
            raise
        assert_supported_form(form, form.get('id'), self.session_id())
        values = form_reply_values(form['presentation']['supported']['_0'])
        self.act(reply_form_action(form['id'], values))
        self.wait_absent(lambda: self.bottom().get('form'), 'supported form reply')
        self.report.scenarios.append(ScenarioResult('form-supported', 'pass'))

    def scenario_unsupported_form(self):
        baseline = self.turn_baseline()
        self.act(send_action('case:form-unsupported'))
        try:
            self.wait_form_request('unsupported')
        except AssertionError:
            self.wait_no_marker('fixture-tools-missing', 'fixture server plugin tools are not loaded')
            raise
        self.wait_form_producer('unsupported')
        try:
            form = self.wait(lambda: self.bottom().get('form'), 'pending unsupported form', 30)
        except AssertionError:
            self.wait_no_marker('fixture-tools-missing', 'fixture server plugin tools are not loaded')
            raise
        assert_unsupported_form(form, form.get('id'), self.session_id())
        form_id = form.get('id')
        title, owner, presentation = form.get('title'), form.get('owner'), form.get('presentation')
        # A TUI switch preserves the same pending request and never submits or cancels it.
        self.switch_to_tui(None)
        self.switch_to_conversation()
        try:
            restored = self.wait(lambda: self.bottom().get('form'), 'restored unsupported form', 30)
        except AssertionError:
            raise AssertionError('unsupported form did not survive the TUI switch') from None
        assert_unsupported_form(restored, form_id, self.session_id())
        if restored.get('title') != title or restored.get('owner') != owner:
            raise AssertionError('unsupported form title or owner changed across the TUI switch')
        if restored.get('presentation') != presentation:
            raise AssertionError('unsupported form reason changed across the TUI switch')
        # An unsupported form is never partially answered or cancelled, in either surface.
        for sent in self.client.actions:
            action = sent['action']
            if 'replyForm' in action and action['replyForm'].get('id') == form_id:
                raise AssertionError('unsupported form was answered')
            if 'cancelForm' in action and action['cancelForm'].get('id') == form_id:
                raise AssertionError('unsupported form was cancelled')
        # Explicit fixture cleanup after preserving and checking the unsupported shape;
        # this also leaves the producer TUI out of the form input mode for later actions.
        location = (self.state().get('location') or {}).get('directory')
        if not location:
            raise AssertionError('unsupported form cleanup location is unresolved')
        self.tui_action({'action': 'cancel-form', 'sessionID': self.session_id(),
                         'formID': form_id, 'location': location},
                        'unsupported form fixture cleanup', 30,
                        terminal=self.setup_form_tui())
        self.wait_absent(lambda: self.bottom().get('form'), 'unsupported form cleanup')
        self.report.scenarios.append(ScenarioResult('form-unsupported', 'pass'))

    def scenario_interrupt(self):
        baseline = self.turn_baseline()
        self.act(send_action('case:slow'))
        self.wait(lambda: self.bottom().get('running') is True, 'running turn')
        self.wait(lambda: next((message for message in self.messages_since(baseline)
                                if message.get('kind') == 'user'), None), 'interrupt turn user fact')
        self.act(enum_case('interrupt'))
        footer = self.wait_refreshed(lambda: next((item for item in self.footers_since(baseline)
                                                  if item.get('interrupted')), None),
                                     'interrupted footer', 45)
        if not footer.get('interrupted'):
            raise AssertionError('explicit interrupt footer is missing')
        elif self.is_24:
            # A fixture tool failure is typed and terminal. An explicit user
            # interrupt is an interrupted footer with no invented failure row.
            if any(tool.get('state') == 'failed' for _, tool in self.tool_rows()
                   if tool.get('toolID') not in baseline['tools']):
                raise AssertionError('explicit interrupt was published as a tool failure')
            if self.state().get('currentTurn') is not None:
                raise AssertionError('explicit interrupt left a running turn')
        self.wait_absent(lambda: self.bottom().get('running'), 'interrupted turn settled')
        self.report.scenarios.append(ScenarioResult('interrupt', 'pass'))

    def scenario_queued(self):
        baseline = self.turn_baseline()
        self.act(send_action('case:slow'))
        self.wait(lambda: self.bottom().get('running') is True, 'running turn')
        self.wait(lambda: next((message for message in self.messages_since(baseline)
                                if message.get('kind') == 'user'), None), 'queued turn user fact')
        self.act(send_action('case:queued'))
        queued = self.wait_refreshed(lambda: self.bottom().get('queued'), 'queued prompt', 30)
        if not queued or not queued[0].get('id'):
            raise AssertionError('queued prompt has no identity')
        self.act(enum_case('cancelQueued', {'id': queued[0]['id']}))
        self.wait_absent_refreshed(lambda: self.bottom().get('queued'), 'queued prompt cancellation')
        self.act(enum_case('interrupt'))
        self.wait_refreshed(lambda: next((item for item in self.footers_since(baseline)
                                          if item.get('interrupted')), None),
                            'interrupted queued turn footer', 45)
        self.report.scenarios.append(ScenarioResult('queued', 'pass'))

    def scenario_revert(self):
        # A fresh conversation keeps the revert oracle independent of earlier
        # interrupt/queue state, while still exercising production Home creation.
        self.use(*self.create(self.project)[:2])
        baseline = self.turn_baseline()
        self.act(send_action('case:revert'))
        self.wait(lambda: self.turn_text(baseline), 'prior reply text', 45)
        self.refresh()
        prior = next((message for message in reversed(self.messages())
                      if message.get('kind') == 'assistant'), None)
        if prior is None:
            raise AssertionError('prior turn has no assistant message')
        prior_id = prior['id']
        before = self.reply_text(through=prior_id)
        if not before:
            raise AssertionError('prior turn has no copyable reply before the revert turn')
        # A controlled running turn: the slow fixture streams while the revert acts.
        running_baseline = self.turn_baseline()
        initial = self.state()
        session = raw_value(initial.get('sessionID'))
        generation = initial.get('selectionGeneration')
        if not session or generation is None:
            raise AssertionError('revert source has no selected session')
        previous_starts = {message.get('created') for message in initial.get('messages') or []
                           if message.get('kind') in ('user', 'synthetic')}
        seen_running, started = False, None
        prompt = 'case:slow'

        def running_user():
            nonlocal seen_running, started
            state = self.state()
            if (raw_value(state.get('sessionID')) != session
                    or state.get('selectionGeneration') != generation):
                raise AssertionError('revert source selection changed while awaiting the prompt')
            if (state.get('bottom') or {}).get('running') is not True:
                if seen_running:
                    raise AssertionError('revert source settled before its prompt appeared')
                return None
            seen_running = True
            owners = {entry.get('messageID') for entry in state.get('entries') or []
                      if ((entry.get('kind') or {}).get('user') or {}).get('text') == prompt}
            new_messages = messages_since(state.get('messages') or [], running_baseline['messages'])
            # The exact owned prompt must be both the first new input and the current
            # turn's input. A coalesced snapshot can already carry the new input and its
            # idle while status still reports busy, so an idle after the first new input
            # proves this observation missed the running=false: the input is closed and a
            # later duplicate case:slow in the next turn is not admissible. A prior
            # turn's lagging idle row precedes the new input and does not close it.
            first_input_index = next((index for index, message in enumerate(new_messages)
                                      if message.get('kind') in ('user', 'synthetic')), None)
            if first_input_index is not None and any(
                    message.get('kind') == 'idle'
                    for message in new_messages[first_input_index + 1:]):
                raise AssertionError('revert source new input closed before the prompt was observed running')
            first_input = (new_messages[first_input_index]
                           if first_input_index is not None else None)
            # Execution can go busy before the authoritative window supplies the new input.
            observed_start = (state.get('currentTurn') or {}).get('startedAt')
            if observed_start is None or observed_start in previous_starts:
                return None
            if started is not None and observed_start != started:
                raise AssertionError('revert source turn changed while awaiting the prompt')
            started = observed_start
            if first_input is None:
                return None
            if (first_input.get('kind') != 'user' or not first_input.get('id')
                    or first_input.get('id') not in owners):
                return None
            if first_input.get('created') != started:
                raise AssertionError('revert source first new input is not the current turn input')
            matches = [message for message in new_messages
                       if message.get('kind') == 'user' and message.get('id') in owners
                       and message.get('id') and message.get('created') == started]
            return matches[0] if len(matches) == 1 else None

        self.act(send_action(prompt))
        user = self.wait(running_user, 'running revert source prompt', 45)
        # Core selects the last eligible assistant at or before the requested boundary.
        # The current running user is not an assistant/compaction, so copy through it
        # must still return the prior reply, never invent a completed current turn.
        if self.reply_text(through=user['id']) != before:
            raise AssertionError('copy through the current user lost the prior eligible reply')
        if self.reply_text(through='msg_not_resident') is not None:
            raise AssertionError('copy through a nonresident boundary must refuse')
        self.act(revert_action(user['id']))
        self.wait(lambda: self.state().get('revertedAt') == user['id'], 'revert boundary', 30)
        # Capture the copy while the revert boundary may still be resident. A provider
        # refresh can prune the suffix; Core then refuses a nonresident boundary rather
        # than inventing an eligible reply.
        immediate = self.reply_text()
        interrupted = self.wait_refreshed(lambda: self.observed_interruptions_since(running_baseline),
                                          'revert interruption footer', 45)
        if not interrupted:
            raise AssertionError('revert did not record the intended interruption')
        resident = any(message.get('id') == user['id'] for message in self.messages())
        if resident:
            after = self.reply_text()
            if after != before:
                state = self.state()
                raise AssertionError(
                    f'revert copy did not retain the prior eligible reply: '
                    f'{after!r} != {before!r} '
                    f'(barrier={state.get("genericOmissionBlocksCopy")}, '
                    f'reverted={state.get("revertedAt")}, '
                    f'messages={[item.get("id") + ":" + str(item.get("kind")) for item in self.messages()]}, '
                    f'footers={[item.get("boundaryMessageID") for item in self.footers()]})'
                )
            if self.reply_text(through=user['id']) != before:
                raise AssertionError('revert copy exposed the boundary turn')
            later = next((message for message in self.messages_since(running_baseline)
                          if message.get('id') != user['id'] and message.get('kind') == 'assistant'), None)
            if later is not None and self.reply_text(through=later['id']) != before:
                raise AssertionError('revert copy exposed a post-boundary assistant')
        else:
            # A nonresident boundary is an explicit refusal in Core, not a reason to
            # search behind it or substitute the previous reply.
            if immediate is not None or self.reply_text() is not None:
                raise AssertionError('nonresident revert boundary exposed copy')
            if self.reply_text(through=user['id']) is not None:
                raise AssertionError('nonresident revert boundary accepted an explicit request')
        if self.reply_text(through='msg_not_resident') is not None:
            raise AssertionError('revert with a nonresident boundary must refuse')
        if self.state().get('revertedAt') != user['id']:
            raise AssertionError('revert boundary changed while interrupted evidence was collected')
        self.act(enum_case('clearRevert'))
        self.wait_absent_refreshed(lambda: self.state().get('revertedAt'), 'revert clear')
        if self.reply_text(through=prior_id) != before:
            raise AssertionError('reply copy before the revert boundary was not restored')
        self.report.scenarios.append(ScenarioResult('revert', 'pass'))

    def scenario_fork(self):
        self.use(*self.create(self.project)[:2])
        baseline = self.turn_baseline()
        self.act(send_action('case:fork'))
        self.wait(lambda: self.turn_text(baseline), 'fork source text', 30)
        original = self.session_id()
        if not original:
            raise AssertionError('fork source has no selected root session')
        self.wait(lambda: original in self.conversation_tabs()[0], 'original root tab', 30)
        self.act(fork_action(None))

        def forked():
            if not self.session_id() or self.session_id() == original:
                return None
            try:
                return fork_root_session(self.state(), self.client.row(self.root), original)
            except AssertionError:
                return None
        fork = self.wait(forked, 'forked root tab selection', 30)
        fork_root_session(self.state(), self.client.row(self.root), original)
        # A fork is a root tab. Returning to the original root is a GUI tab selection,
        # not showSession(nil): that action only returns from a real child to its owning root.
        terminal, attachment = self.select_conversation_root(original)

        def host_route():
            row = self.client.row(self.root) or {}
            snapshot = (row.get('openCodeNativeTabs') or {}).get('snapshot') or {}
            tabs = [raw_harness(item) for item in snapshot.get('tabs') or []]
            if not snapshot.get('complete') or raw_harness(snapshot.get('route')) != original:
                return None
            return snapshot.get('route') if original in tabs and fork in tabs else None
        self.wait(host_route, 'Host-confirmed original root route', 30)
        self.wait(lambda: self.session_id() == original, 'returned original root', 30)
        tabs, selected = self.conversation_tabs()
        if original not in tabs or fork not in tabs or selected != original:
            raise AssertionError('original root was not restored as the selected conversation tab')
        if raw_value(self.state().get('parent')) is not None:
            raise AssertionError('restored original root was represented as a child')
        if (self.root, self.attachment) != (terminal, attachment):
            raise AssertionError('GUI root select changed the conversation terminal or attachment')
        if any('showSession' in action for action in self.client.actions):
            raise AssertionError('fork return used showSession instead of a GUI root tab select')
        self.report.scenarios.append(ScenarioResult('fork', 'pass'))

    def scenario_directories_and_child(self):
        root, attachment = self.root, self.attachment
        original = self.session_id()
        if not original:
            raise AssertionError('child source has no selected root session')
        root_location = (self.state().get('location') or {}).get('directory')
        if not root_location:
            raise AssertionError('child source location is unresolved')
        second = prepare_second_project(self.base)
        known = second / 'child-known.txt'
        content = b'fixture child attachment content'
        if known.exists():
            if known.read_bytes() != content:
                raise AssertionError('fixture child attachment changed')
        else:
            write_private(known, content)
        self.setup_form_tui()
        text = 'case:child see attached child-known.txt'
        marker = 'child-known.txt'
        start = text.index(marker)
        mention = {'start': start, 'end': start + len(marker), 'text': marker}
        result = self.tui_action({
            'action': 'child', 'rootSessionID': original, 'rootLocation': root_location,
            'secondDirectory': str(second), 'childTitle': 'Fixture child',
            'promptText': text, 'promptFileURI': known.as_uri(), 'promptMention': mention,
        }, 'owned TUI true child production', 90, terminal=self.form_terminal)
        family = result.get('family') or []
        child = child_family_facts(
            {'id': result.get('childID'), 'parentID': result.get('parentID'),
             'location': {'directory': result.get('location')}},
            {'id': original, 'location': {'directory': root_location}}, str(second))
        if original not in family or child not in family:
            raise AssertionError('owned TUI family proof does not contain the true child')
        file_fact = result.get('file') or {}
        if (file_fact.get('name') != marker
                or (file_fact.get('source') or {}).get('type') != 'uri'
                or (file_fact.get('source') or {}).get('uri') != known.as_uri()
                or (file_fact.get('mention') or {}).get('start') != mention['start']
                or (file_fact.get('mention') or {}).get('end') != mention['end']):
            raise AssertionError('owned TUI message evidence changed its typed file attachment')
        evidence = self.wait(lambda: self.attachment_evidence(marker, content.decode()),
                             'fixture HTTP child attachment evidence', 30)
        if not evidence.get('name') or not evidence.get('content'):
            raise AssertionError('fixture HTTP prompt did not receive the child attachment')
        self.select_child_session(child)
        self.wait(lambda: self.session_id() == child
                  and raw_value(self.state().get('parent')) == original,
                  'child selection after family proof', 30)
        self.wait(lambda: (self.state().get('location') or {}).get('directory') == str(second),
                  'authoritative child directory', 30)

        def local_options():
            options = self.state().get('options') or {}
            names = {item.get('name') for item in options.get('agents') or []}
            commands = {item.get('name') for item in options.get('commands') or []}
            return options if (EXPECTED_FIXTURE_AGENT['name'] in names
                               and EXPECTED_FIXTURE_COMMAND['name'] in commands) else None
        options = self.wait(local_options, 'child-local project options', 30)
        assert_child_options(options)
        files = self.client.files(self.root, 'child-known')
        if not isinstance(files, list) or not any(
                str(item).replace('file://', '').endswith('child-known.txt') for item in files):
            raise AssertionError('conversation file listing did not use the child directory')
        user = result.get('userID')
        self.wait(lambda: next((message for message in self.messages()
                                if message.get('id') == user and message.get('kind') == 'user'), None),
                  'newly admitted child prompt message', 30)
        self.act(show_session_action(None))
        self.wait(lambda: self.session_id() == original
                  and raw_value(self.state().get('parent')) is None,
                  'child return to owning root', 30)
        if (self.state().get('location') or {}).get('directory') != root_location:
            raise AssertionError('owning root location changed after child return')
        self.report.scenarios.append(ScenarioResult('directories-child', 'pass'))

    def create_attachment_file(self, path):
        """A fixture-owned file inside the explicit child project; no outside-path read."""
        if path.parent != self.second:
            raise AssertionError('attachment must live inside the child project directory')
        return path

    def attachment_evidence(self, name, content):
        return attachment_prompt_evidence(ScriptedFixtureModel.last_prompt or {}, name, content)

    def scenario_tui_attach(self):
        tui = self.switch_to_tui(None)
        try:
            row = self.client.row(tui)
            if not row or 'running' not in (row.get('process') or {}):
                raise AssertionError('attached TUI process is not running')
        except AssertionError:
            raise
        self.client.call('detach', {'_0': self.current_owner()})
        self.tool_attachment = None
        attachment, controlling = self.client.attach_pty(tui)
        if not controlling:
            raise Blocked('the detached TUI attachment did not regrant control')
        self.tool_attachment = attachment
        if not self.client.row(tui):
            raise AssertionError('detached TUI record disappeared')
        # Return the same record to its conversation surface; this retires the TUI
        # lease through the existing switch path, never End.
        self.switch_to_conversation()
        self.report.scenarios.append(ScenarioResult('tui-attach', 'pass'))

    def switch_with_tool(self):
        """One conversation lifetime proves both switch directions while a tool runs.

        The fixture-owned completion gate keeps the exact tool running across both switches;
        the gate is released only after a fresh conversation snapshot still shows that ID
        running. Completion and the absence of an interrupt footer are then asserted.
        """
        terminal, attachment, session = self.create(self.project)
        if session.get('surface') != 'conversation':
            raise Blocked('conversation surface unavailable for switch scenario')
        record = raw_value(session.get('recordID'))
        if not record:
            raise AssertionError('switch source has no stable record identity')
        self.use(terminal, attachment)
        warmup = self.turn_baseline()
        self.act(send_action('case:send'))
        self.wait(lambda: self.turn_text(warmup), 'switch warmup text', 30)
        # Text can precede status delivery; settle warmup before taking the exclusion baseline.
        self.wait(lambda: current_turn_result(self.status(), self.session_id(), warmup),
                  'switch warmup structured success', 30)
        self.refresh()
        self.arm_completion_gate()
        baseline = self.turn_baseline()
        self.act(send_action('case:switch-tool'))
        running = self.wait(lambda: next(
            ((entry, tool) for entry, tool in self.tool_rows()
             if tool.get('state') == 'running' and tool.get('toolID') not in baseline['tools']),
            None), 'current running tool before switch')
        tool_id = running[1]['toolID']
        self.wait(lambda: raw_harness((self.client.row(self.root) or {})
                                      .get('openCodeConversationSelected')) == self.session_id(),
                  'Host selected switch root', 30)
        core = self.owned_core_identity()
        selected = self.session_id()

        def still_running():
            return any(tool.get('toolID') == tool_id and tool.get('state') == 'running'
                       for _, tool in self.tool_rows())

        tui = self.switch_to_tui('fixture GUI draft')
        tui_attachment = self.tool_attachment
        if (raw_value((self.client.row(self.root) or {}).get('recordID')) != record
                or self.owned_core_identity() != core or self.root in (None, terminal)
                or tui_attachment in (None, attachment)):
            raise AssertionError('GUI to TUI switch changed the record/core or reused its terminal/attachment')
        self.assert_draft_never_in_argv('fixture GUI draft', self.root)
        # The switched TUI did not stop the tool; the conversation attachment still streams.
        if not still_running():
            raise AssertionError('tool was not running after the GUI to TUI switch')
        self.switch_to_conversation()
        # The fresh conversation projection may need to hydrate before its snapshot
        # exposes the exact tool row; wait for the same ID, never infer from switch success.
        self.wait(lambda: still_running(), 'switched tool running after TUI to GUI', 30)
        if (raw_value((self.client.row(self.root) or {}).get('recordID')) != record
                or self.owned_core_identity() != core or self.root in (None, terminal, tui)
                or self.session_id() != selected or self.attachment in (None, attachment, tui_attachment)):
            raise AssertionError('TUI to GUI switch changed the record/core/session or reused its terminal/attachment')
        self.release_completion_gate(tool_id)
        completed = self.wait(lambda: next(
            ((entry, tool) for entry, tool in self.tool_rows()
             if tool.get('toolID') == tool_id and tool.get('state') == 'completed'), None),
            'exact switched tool completion', 60)
        if not completed:
            raise AssertionError('the switched tool did not complete')
        if any(footer.get('interrupted') for footer in self.footers_since(baseline)):
            raise AssertionError('switch implicitly interrupted the running tool')
        if self.is_24 and any(tool.get('state') == 'failed' for _, tool in self.tool_rows()
                              if tool.get('toolID') == tool_id):
            # Surface handoff is not a user cancel: it must not publish a typed
            # tool failure for the tool that stayed running across both switches.
            raise AssertionError('2.4 non-user handoff published a typed tool failure')
        # The final footer must be anchored on this turn's own final assistant text entry,
        # never the warmup or a historical boundary. Then wait for a distinct current-turn
        # structured result; a retained warmup result or idle/HTTP acceptance cannot satisfy
        # it. The footer is re-read after that wait so a later interrupt marker still fails.
        final_text = self.wait(lambda: self.turn_text(baseline), 'switched final assistant text', 60)
        new_ids = {message.get('id') for message in self.messages_since(baseline)
                   if message.get('kind') == 'assistant'}
        final_entry = next((entry for entry in reversed(self.text_entries())
                            if entry.get('messageID') in new_ids and
                            (entry.get('kind') or {}).get('text', {}).get('_0') == final_text), None)
        if final_entry is None:
            raise AssertionError('switched turn has no identifiable final text entry')
        final_message = final_entry.get('messageID')
        self.wait_refreshed(lambda: completed_switch_footer(self.footers_since(baseline), baseline,
                                                            final_message),
                            'switch completion footer', 60)
        result = self.wait(lambda: current_turn_result(self.status(), self.session_id(), baseline),
                           'switched current-turn structured result', 60)
        footer = switch_turn_footer(self.footers_since(baseline), baseline, final_message)
        if footer is None:
            raise AssertionError('switch completion footer did not follow the switched turn')
        if footer.get('interrupted'):
            raise AssertionError('switch turn was interrupted while the result wait completed')
        if not switch_turn_result_follows(result, footer, self.session_id(), baseline):
            raise AssertionError('switch turn result is not this turn\'s structured success')
        if any(footer.get('interrupted') for footer in self.footers_since(baseline)):
            raise AssertionError('switch introduced an interrupted footer')
        # The disposable gate stops its own Host after every required scenario; do not
        # send an End that the shared core may refuse while other owned work is present.
        self.root = None
        self.attachment = None

    def arm_completion_gate(self):
        """Reset the fixture-owned completion gate before starting the switch turn."""
        gate, released = completion_gate_paths(self.base)
        for path in (gate, released):
            try:
                path.unlink()
            except FileNotFoundError:
                pass

    def release_completion_gate(self, tool_id):
        _, released = completion_gate_paths(self.base)
        if not released.exists():
            write_private(released, json.dumps({'toolID': tool_id}).encode())

    def assert_draft_never_in_argv(self, draft, terminal):
        row = self.client.row(terminal)
        if row is None:
            raise AssertionError('switched TUI record is missing')
        if draft in json.dumps(row):
            raise AssertionError('GUI draft entered the TUI surface/argv')

    def scenario_switches(self):
        self.switch_with_tool()
        self.report.scenarios.append(ScenarioResult('switch-gui-to-tui', 'pass',
                                                    'shared flow, GUI to TUI half asserted'))
        self.report.scenarios.append(ScenarioResult('switch-tui-to-gui', 'pass',
                                                    'shared flow, TUI to GUI half asserted'))

    def scenario_compaction(self):
        self.use(*self.create(self.project)[:2])
        baseline = self.turn_baseline()
        self.act(send_action('case:compact'))
        self.wait(lambda: self.turn_text(baseline), 'compaction source text', 30)
        self.act(enum_case('compact'))
        try:
            message = self.wait_refreshed(lambda: next((item for item in self.messages()
                                                        if item.get('kind') == 'compaction'
                                                        and 'completed' in (item.get('compaction') or {})), None),
                                          'completed compaction message', 60)
        except AssertionError:
            self.wait_no_marker('compaction-hook-missing', 'actual native compaction producer unavailable')
            raise
        summary = message['compaction']['completed']['summary'].strip()
        if summary != 'fixture compaction summary':
            raise AssertionError('compaction summary was not retained as completed text')
        if self.reply_text() != 'fixture compaction summary':
            raise AssertionError('compaction copy did not select the completed summary')
        self.report.scenarios.append(ScenarioResult('compaction', 'pass'))

    def scenario_multi_step(self):
        # The preceding compaction owns a live root; reuse it instead of allocating
        # another disposable conversation in the same gate.
        if self.root is None or self.attachment is None:
            self.use(*self.create(self.project)[:2])
        warmup = self.turn_baseline()
        self.act(send_action('case:send'))
        self.wait(lambda: self.turn_text(warmup), 'multi-step warmup text', 30)
        self.refresh()
        baseline = self.turn_baseline()
        self.act(send_action('case:multi-step'))
        self.wait(lambda: self.turn_text(baseline), 'multi-step final text', 60)
        new_ids = {message.get('id') for message in self.messages_since(baseline)
                   if message.get('kind') == 'assistant'}
        final_entry = next((entry for entry in reversed(self.text_entries())
                            if entry.get('messageID') in new_ids), None)
        if final_entry is None:
            raise AssertionError('multi-step turn has no final text entry')
        final_message = final_entry.get('messageID')
        footer = self.wait_refreshed(
            lambda: next((item for item in self.footers_since(baseline)
                          if item.get('lastEntryID', '').split(':')[0] == final_message), None),
            'multi-step footer', 60)
        if not footer.get('lastEntryID'):
            raise AssertionError('multi-step footer has no boundary entry')
        if footer.get('interrupted'):
            raise AssertionError('multi-step turn was marked interrupted')
        if footer['lastEntryID'].split(':')[0] != final_message:
            raise AssertionError('footer did not follow the final step boundary')
        if self.is_24:
            assistant_rows = [row for row in self.authoritative_rows([])
                              if row.get('id') not in baseline['messages']]
            if len(assistant_rows) < 2:
                raise AssertionError('2.4 multi-step turn has no prior streaming step')
            if not first_token_is_distinct(assistant_rows):
                raise AssertionError('2.4 firstToken was not measurably after request creation')
            expect_positive_rate((footer.get('line') or {}).get('tokensPerSecond'),
                                 row_rate(assistant_rows), '2.4 completed footer rate')
            if self.state().get('currentTurn') is not None:
                raise AssertionError('2.4 completed turn retained a running-rate summary')
        self.root = None
        self.attachment = None
        self.report.scenarios.append(ScenarioResult('multi-step', 'pass'))

    def run(self):
        self.setup_root()
        steps = [
            ('send', self.scenario_send),
            ('tool', self.scenario_tool),
            ('permission', self.scenario_permission),
            ('form-supported', self.scenario_supported_form),
            ('form-unsupported', self.scenario_unsupported_form),
            ('interrupt', self.scenario_interrupt),
            ('queued', self.scenario_queued),
            ('revert', self.scenario_revert),
            ('fork', self.scenario_fork),
            ('directories-child', self.scenario_directories_and_child),
            ('tui-attach', self.scenario_tui_attach),
            ('switch-gui-to-tui', self.scenario_switches),
            ('switch-tui-to-gui', None),
            ('compaction', self.scenario_compaction),
            ('multi-step', self.scenario_multi_step),
        ]
        names = [name for name, _ in steps]
        for name, step in steps:
            before = len(self.report.scenarios)
            if step is None:
                continue  # The shared switch flow reports both directions.
            try:
                step()
            except Blocked as error:
                self.report.scenarios.append(ScenarioResult(name, 'blocked', str(error)))
                if name == 'switch-gui-to-tui':
                    self.report.scenarios.append(ScenarioResult('switch-tui-to-gui', 'blocked', str(error)))
            except AssertionError as error:
                self.report.scenarios.append(ScenarioResult(name, 'fail', str(error)))
                if name == 'switch-gui-to-tui':
                    self.report.scenarios.append(ScenarioResult('switch-tui-to-gui', 'fail', str(error)))
            except Exception as error:  # A wire/shape error is a failed gate, never a pass.
                detail = failure_detail(error)
                self.report.scenarios.append(ScenarioResult(name, 'fail', detail))
                if name == 'switch-gui-to-tui':
                    self.report.scenarios.append(ScenarioResult('switch-tui-to-gui', 'fail', detail))
            if len(self.report.scenarios) == before:
                self.report.scenarios.append(ScenarioResult(name, 'fail', 'scenario produced no result'))
        reported = {item.name for item in self.report.scenarios}
        for name in names:
            if name not in reported:
                self.report.scenarios.append(ScenarioResult(name, 'fail', 'scenario produced no result'))


def run_native(binary, host, openapi, event_root, runtime_version=NATIVE_VERSION,
               source_version=None, evidence_version=None):
    """Run the native gate for an explicit runtime against an explicit source pin.

    `runtime_version` must be the exact installed release the binary reports and
    `source_version` the reviewed upstream evidence minor. They are intentionally
    independent: a V1 check may run an exact 2.4.1 runtime against reviewed 2.4.2
    source evidence. `openapi`/`event_root` are accepted for interface parity and
    audit; static checks already ran against them.
    """
    del openapi, event_root
    base = private_directory()
    report = NativeReport(directory=str(base), runtime_version=runtime_version,
                          source_version=source_version, evidence_version=evidence_version)
    processes = []
    client = None
    fixture = None
    runtime_identity = None
    try:
        smoke().prepare_workspace(base)
        prepare_second_project(base)
        env = native_environment(base, binary)
        # The child-location fixture owns a project-local opencode.json. Every project
        # directory remains disposable; HOME/XDG stay private.
        env.pop('OPENCODE_DISABLE_PROJECT_CONFIG', None)
        # The owned TUI producer also runs in a surface-switched TUI; its plugin is
        # launch-scoped to this disposable Host and never touches global configuration.
        env.update(prepare_form_driver(base))
        # The exact runtime version is checked in the sanitized environment before any
        # Host or model starts. The disposable fixture configuration is built for the
        # same declared runtime; an unrecognized runtime must block rather than skip it.
        try:
            runtime = smoke().verify_runtime(Path(binary), runtime_version, env, base / 'project')
        except (OSError, ValueError, TimeoutError) as error:
            raise Blocked(f'binary is not an executable exact {runtime_version}: {type(error).__name__}')
        runtime_identity = runtime.stat()
        host_path = shared().validate_host(Path(host))
        if not host_path.is_file() or not os.access(host_path, os.X_OK):
            raise Blocked('Host is not executable')
        ScriptedFixtureModel.directory = base
        fixture = http.server.ThreadingHTTPServer(('127.0.0.1', 0), ScriptedFixtureModel)
        fixture.daemon_threads = True
        threading.Thread(target=fixture.serve_forever, daemon=True).start()
        write_fixture_plugin(base, runtime_version)
        config = conversation_fixture_configuration(base, fixture.server_address[1], runtime_version)
        config_path = base / 'selected.json'
        write_private(config_path, json.dumps(config).encode())
        env['OPENCODE_CONFIG'] = str(config_path)
        env = fixture_login_environment(base, env)

        def spawn(argv, log):
            descriptor = os.open(base / log, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(descriptor, 'wb') as output:
                child = subprocess.Popen(argv, env=env, cwd=base / 'project', stdin=subprocess.DEVNULL,
                                         stdout=output, stderr=subprocess.STDOUT, start_new_session=True)
            processes.append(child)
            return child

        namespace = 'test.muxhaven.conversation.' + uuid.uuid4().hex
        host_child = spawn([str(host_path), '--namespace', namespace,
                            '--storage-path', str(base / 'store'), '--socket-base', str(base)], 'host.log')
        control = base / f'mh-{_fnv(namespace):x}' / 'c'
        try:
            smoke().until(control.exists, 45)
        except TimeoutError:
            raise Blocked('disposable Host control socket did not appear')
        client = ConversationClient(control)
        if not client.supports_conversation(runtime_version):
            required = max(CONVERSATION_MINIMUM_LAUNCH_REVISION,
                           required_launch_revision(runtime_version))
            raise Blocked(f'Host does not advertise conversation revision 1 '
                          f'at launch revision {required}')
        ScenarioRunner(client, base, report, host_pid=host_child.pid, environment=env,
                       runtime_version=runtime_version).run()
        if any(item.status == 'fail' for item in report.scenarios):
            report.error = 'one or more native scenarios failed'
        elif any(item.status == 'blocked' for item in report.scenarios):
            report.blocked = 'one or more native scenarios are blocked'
        else:
            report.error = None
        del host_child
    except Blocked as error:
        report.blocked = str(error)
    except WireError as error:
        report.error = failure_detail(error)
    except Exception as error:
        report.error = f'{type(error).__name__}: {error}'
    finally:
        cleanup = []
        if client is not None:
            # The disposable Host is owned by this run and is stopped below. End each
            # record best-effort; an unconfirmed shared cleanup is not a fixture pass
            # signal, and the process-exit check below remains mandatory.
            try:
                rows, _ = client._body_value('list', client.call('list'), 'sessions', ('_0', '_1'))
                live = [row['id'] for row in rows if 'running' in row.get('process', {})]
                if live:
                    try:
                        client.call('terminateForQuit', {'_0': live})
                    except Exception:
                        pass
                for row in rows:
                    try:
                        client.call('forget', {'_0': row['id']})
                    except Exception:
                        pass
                try:
                    client.call('stopIfIdle')
                except Exception:
                    pass
            except Exception:
                pass
            try:
                client.close()
            except Exception:
                cleanup.append('client-close')
        for child in reversed(processes):
            try:
                smoke().stop(child)
            except Exception:
                cleanup.append('owned-process-stop')
        if any(child.poll() is None for child in processes):
            cleanup.append('owned-process-exit')
        if fixture is not None:
            try:
                fixture.shutdown()
                fixture.server_close()
            except Exception:
                cleanup.append('fixture-model-stop')
        if runtime_identity is not None:
            try:
                after = Path(binary).stat()
                unchanged = ((runtime_identity.st_dev, runtime_identity.st_ino,
                              runtime_identity.st_mtime_ns, runtime_identity.st_size)
                             == (after.st_dev, after.st_ino, after.st_mtime_ns, after.st_size))
                if not unchanged:
                    cleanup.append('binary-changed')
            except OSError:
                cleanup.append('binary-missing')
        report.cleanup_failures = cleanup
        report.fixture_requests = ScriptedFixtureModel.requests
        summary = {
            'passed': report.passed,
            'runtime_version': report.runtime_version,
            'source_version': report.source_version,
            'evidence_version': report.evidence_version,
            'scenarios': [{'name': item.name, 'status': item.status, 'detail': item.detail}
                          for item in report.scenarios],
            'blocked': report.blocked,
            'error': report.error,
            'cleanup_failures': cleanup,
            'fixture_requests': ScriptedFixtureModel.requests,
            'manual_acceptance': 'open: real provider, human switching, notifications and GUI rendering',
        }
        try:
            write_private(base / 'result.json', json.dumps(summary, indent=2).encode())
        except OSError:
            pass
    return report


def print_report(report, out=sys.stdout):
    print(f'Native evidence directory: {report.directory}', file=out)
    print(f'Runtime version: {report.runtime_version}', file=out)
    if report.source_version is not None:
        print(f'Source evidence version: {report.source_version}', file=out)
    if report.evidence_version is not None and report.evidence_version != report.source_version:
        print(f'Event evidence manifest version: {report.evidence_version}', file=out)
    for item in report.scenarios:
        detail = f' - {item.detail}' if item.detail else ''
        print(f'Native scenario {item.name}: {item.status}{detail}', file=out)
    print(f'Fixture model requests: {report.fixture_requests}', file=out)
    if report.blocked:
        print(f'Native gate blocked: {report.blocked}', file=out)
    if report.error:
        print(f'Native gate failed: {report.error}', file=out)
    if report.cleanup_failures:
        print('Native cleanup failed: ' + ', '.join(report.cleanup_failures), file=out)
    if report.passed:
        print('Native fixture gate passed; real-provider and human acceptance stay manual', file=out)
    else:
        print('Native gate did not pass; the allowlist is unchanged', file=out)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('binary', nargs='?')
    parser.add_argument('--static-only', action='store_true')
    parser.add_argument('--host')
    parser.add_argument('--openapi', required=True)
    parser.add_argument('--event-source-root')
    parser.add_argument(
        '--expect-version', '--runtime-version', dest='runtime_version',
        metavar='X.Y.Z', default=NATIVE_VERSION,
        help=f'exact OpenCode runtime release (default: {NATIVE_VERSION}); '
             f'reviewed releases only: {", ".join(RUNTIME_VERSIONS)}')
    parser.add_argument(
        '--source-version', metavar='X.Y.Z',
        help='exact upstream source/evidence release for --event-source-root; '
             'must name a committed reviewed pin whose source hashes match that root')
    options = parser.parse_args(argv)
    if options.runtime_version not in RUNTIME_VERSIONS:
        parser.error('--expect-version must name one of the five reviewed releases: '
                     + ', '.join(RUNTIME_VERSIONS))
    if options.event_source_root is None:
        if options.source_version is not None:
            parser.error('--source-version requires --event-source-root')
    if not options.static_only:
        if not options.binary:
            parser.error('an explicit OpenCode binary is required without --static-only')
        if not options.host:
            parser.error('--host is required without --static-only')
        if not options.event_source_root:
            parser.error('--event-source-root is required without --static-only')
    evidence_version = None
    if options.event_source_root is not None:
        try:
            options.source_version, evidence_path = resolve_event_evidence(options.source_version)
            evidence = json.loads(evidence_path.read_text())
            evidence_version = evidence.get('version') if isinstance(evidence, dict) else None
        except (OSError, ValueError, json.JSONDecodeError) as error:
            print(f'Event evidence could not be read: {error}', file=sys.stderr)
            return 1
    try:
        code = run_static(options.openapi, options.event_source_root, out=sys.stdout,
                          source_version=options.source_version)
    except (OSError, ValueError, json.JSONDecodeError) as error:
        print(f'Static inputs could not be read (openapi/source/subset/evidence): {error}', file=sys.stderr)
        return 1
    if code:
        return code
    if options.static_only:
        return 0
    binary = Path(options.binary)
    if not binary.is_file() or not os.access(binary, os.X_OK):
        print('OpenCode binary is missing or not executable; no process was started', file=sys.stderr)
        return 1
    host = Path(options.host)
    if not host.is_file() or not os.access(host, os.X_OK):
        print('Host binary is missing or not executable; no process was started', file=sys.stderr)
        return 1
    report = run_native(binary, host, options.openapi, options.event_source_root,
                        runtime_version=options.runtime_version,
                        source_version=options.source_version,
                        evidence_version=evidence_version)
    print_report(report, out=sys.stdout)
    return 0 if report.passed else 1


if __name__ == '__main__':
    sys.exit(main())
