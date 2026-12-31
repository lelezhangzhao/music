"""本机天工试包 worker（本地曲库音乐项目）。TIANGONG_API_BASE 须包含 /api/v1/dev。"""
import base64
import contextlib
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import select
import signal
import subprocess
import sys
import tarfile
import tempfile
import time
from urllib.parse import urlsplit
from uuid import uuid4

ROOT = Path(__file__).resolve().parents[2]
BUILD = ROOT / 'tools/tiangong/build-trial.sh'
HEARTBEAT = 5
PROGRESS = '[进展] '
EDITABLE = re.compile(r'lib/[\w./-]+\.dart')
READONLY = frozenset((
    'lib/services/api_client.dart',
    'lib/services/tiangong_controller.dart',
    'lib/ui/tiangong_page.dart',
    'lib/models/dev_task.dart',
))
INSTRUCTIONS = '''你在全新临时副本中制作本地曲库音乐 App 试用版。按历史需求及最新反馈重做完整修改，历史授权无效。
只能读已有 lib/ 下的 Dart 文件；其中 lib/services/api_client.dart、lib/services/tiangong_controller.dart、lib/ui/tiangong_page.dart、lib/models/dev_task.dart 只读不可改（天工坊自身的通信与页面，不要修改）。不得执行命令、联网、读其他路径或部署。
每轮只返回一个 JSON 对象，不用 Markdown。需要澄清时返回 {"kind":"single|multi|text","text":"问题","options":["选项"]}，kind 三选一。
优先使用下面的受控文件接口，不能调用 shell。可分段读取（按字符，从 0 开始）：
{"kind":"read","path":"lib/main.dart","start":0}；精确替换唯一一处：
{"kind":"edit","path":"lib/main.dart","old":"原片段","new":"新片段"}。每次等待结果再继续。
请求不在 files 清单中的文件或未知操作会返回错误提示，请按提示改用受支持的 read/edit；连续 3 次无效将终止任务。
完成后返回 {"kind":"done","text":"修改摘要"}。测试、构建由本机负责，正式发布只能人工申请。
'''


def link_check(text):
    text = re.sub(r'[\s。！？?!，,]', '', text)
    return re.fullmatch(r'(?:请)?(?:帮我)?(?:验证|检查|测试|自检)(?:一下|一遍|一次)?(?:天工坊|开发|消息)?链路(?:是否|是不是)?(?:正确|正常|通畅|通|连通)?|链路自检', text) is not None


class TaskError(ValueError):
    pass


class LostLease(Exception):
    pass


class API:
    def __init__(self, base, token):
        self.url = urlsplit(base.rstrip('/'))
        local = self.url.hostname in ('localhost', '127.0.0.1', '::1')
        if not self.url.hostname or not token or self.url.username or self.url.query or self.url.fragment:
            raise ValueError('请配置 TIANGONG_API_BASE 与 TIANGONG_WORKER_TOKEN')
        self.connection = http.client.HTTPSConnection
        if self.url.scheme == 'http' and local:
            self.connection = http.client.HTTPConnection
        elif self.url.scheme != 'https':
            raise ValueError('非本机 API 必须使用 HTTPS')
        self.token = token
        self.pending = {}
        self.next_review = 0

    def check_reviews(self):
        # 待验收不阻塞其他任务；仅原租约可接收一次批准，不执行发布操作。
        if time.monotonic() < self.next_review:
            return
        self.next_review = time.monotonic() + HEARTBEAT
        for task_id, (lease, build_id) in list(self.pending.items()):
            try:
                result = self._post(task_id + '/event', {'lease': lease}, None, None)
            except LostLease:
                self.pending.pop(task_id)
                continue
            except (OSError, http.client.HTTPException, ValueError):
                # 暂时不可达不能中断另一任务；下次心跳再查，服务端保证只交付一次。
                continue
            if result['status'] == 'ready':
                continue
            self.pending.pop(task_id)
            if result['status'] == 'approved':
                print('收到正式发布申请（仅人工处理）:', task_id, build_id, flush=True)

    def post(self, path, body, lease=None, beat=None):
        try:
            return self._post(path, body, lease, beat)
        except (OSError, http.client.HTTPException, json.JSONDecodeError) as exc:
            # 结果未知时丢弃本地会话，由超时回收机制重新认领，不重放事件或授权。
            raise LostLease from exc

    def _post(self, path, body, lease, beat):
        headers = {'Authorization': 'Bearer ' + self.token}
        if lease:
            headers.update({'Content-Type': 'application/octet-stream', 'X-Lease': lease,
                            'Content-Length': str(os.fstat(body.fileno()).st_size)})
        else:
            headers['Content-Type'] = 'application/json'
            body = json.dumps(body, ensure_ascii=False).encode()
        with contextlib.closing(self.connection(self.url.hostname, self.url.port, timeout=30)) as conn:
            if beat:
                stream = body

                def chunks():
                    while chunk := stream.read(256 * 1024):
                        beat()
                        yield chunk

                body = chunks()
            conn.request('POST', self.url.path + '/worker/' + path, body, headers)
            response = conn.getresponse()
            if response.status == 409:
                raise LostLease
            if response.status >= 500:
                raise OSError('API unavailable')
            if response.status != 200:
                raise ValueError('API rejected request')
            return json.loads(response.read(4 << 20))


class Job:
    def __init__(self, api, task_id, lease):
        if not re.fullmatch('[a-zA-Z0-9_-]+', task_id) or not lease:
            raise ValueError('invalid claim')
        self.api, self.task_id, self.lease = api, task_id, lease
        self.next_beat = 0

    def event(self, **fields):
        self.api.check_reviews()
        result = self.api.post(self.task_id + '/event', {'lease': self.lease, **fields})
        if result['status'] not in ('waiting', 'running', 'testing', 'building') and result['status'] != fields.get('status'):
            raise LostLease
        self.next_beat = time.monotonic() + HEARTBEAT
        return result

    def beat(self):
        if time.monotonic() >= self.next_beat:
            self.event()

    def ask(self, kind, text, options=()):
        question = dict(id=uuid4().hex, kind=kind, text=text[:8192], options=options)
        result = self.event(status='waiting', question=question)
        while result['status'] == 'waiting':
            time.sleep(HEARTBEAT)
            result = self.event()
        answer = result.get('answer')
        if result['status'] != 'running' or not answer or answer['question_id'] != question['id']:
            raise LostLease
        return answer['allow'] is True if kind == 'permission' else answer['text']


@contextlib.contextmanager
def child(args, cwd, env, interactive=False):
    io = subprocess.PIPE if interactive else subprocess.DEVNULL
    with subprocess.Popen(args, cwd=cwd, env=env, start_new_session=True,
                          stdin=io, stdout=io, stderr=subprocess.DEVNULL) as proc:
        try:
            yield proc
        finally:
            with contextlib.suppress(ProcessLookupError):
                os.killpg(proc.pid, signal.SIGKILL)


def acp_command(work):
    # 空文件系统，无宿主 shell、Git、配置、历史或可写源码；只挂载 CLI 自身登录文件。
    args = ['/usr/bin/bwrap', '--die-with-parent', '--unshare-pid', '--unshare-ipc',
            '--proc', '/proc', '--dev', '/dev', '--tmpfs', '/tmp',
            '--ro-bind', Path.home() / '.local/bin/traecli', '/bin/traecli',
            '--ro-bind', Path.home() / '.trae/cli/auth.json', '/home/worker/.trae/cli/auth.json',
            '--ro-bind', work, '/work', '--chdir', '/work']
    for path in ('/etc/resolv.conf', '/etc/hosts', '/etc/ssl/certs'):
        args.extend(['--ro-bind', path, path])
    args.extend(['--', '/bin/traecli', 'acp', 'serve', '-c', 'sandbox_mode="read-only"',
                 '-c', 'approval_policy="on-request"', '--disallowed-tool', 'Bash(*)'])
    # 不让模型直接检索进程登录区；只由 file_action 返回白名单文件内容。
    for tool in ('Read', 'Grep', 'Glob', 'WebFetch', 'WebSearch', 'Edit', 'Write'):
        args.extend(['--disallowed-tool', tool])
    for feature in ('shell_tool', 'unified_exec', 'plugins', 'hooks', 'multi_agent', 'multi_agent_v2'):
        args.extend(['--disable', feature])
    return args


class ACP:
    def __init__(self, proc, job, files):
        self.proc, self.job, self.files = proc, job, files
        self.sequence = 0
        self.buffer = bytearray()
        self.calls = {}
        self.reported_reads = set()
        self.invalid = 0

    def send(self, **data):
        self.proc.stdin.write(json.dumps({'jsonrpc': '2.0', **data}, ensure_ascii=False).encode() + b'\n')
        self.proc.stdin.flush()

    def receive(self, deadline):
        while True:
            self.job.beat()
            if time.monotonic() > deadline or len(self.buffer) > 4 << 20:
                raise TimeoutError('ACP')
            end = self.buffer.find(b'\n')
            if end >= 0:
                line = self.buffer[:end]
                del self.buffer[:end + 1]
                return json.loads(line)
            if select.select([self.proc.stdout], [], [], 1)[0]:
                chunk = os.read(self.proc.stdout.fileno(), 65536)
                if not chunk:
                    raise RuntimeError('ACP stopped')
                self.buffer.extend(chunk)

    def permission(self, params):
        call = params.get('toolCall', {})
        prior = self.calls.pop(call.get('toolCallId'), {})
        raw = call.get('rawInput') or prior.get('rawInput') or {}
        path = (raw.get('file_path') or raw.get('path') or '').removeprefix('/work/')
        once = next((o['optionId'] for o in params.get('options', []) if o['kind'] == 'allow_once'), None)
        # ACP 沙箱只读。写入仅经下方确定性的文本替换，不放行任何提权/命令请求。
        if (once and call.get('kind', prior.get('kind')) == 'read' and path in self.files
                and set(raw) <= {'file_path', 'path', 'limit', 'offset'}
                and not ('path' in raw and 'file_path' in raw)
                and self.job.ask('permission', '允许本次读取临时副本 ' + path + '？')):
            return {'outcome': 'selected', 'optionId': once}
        return {'outcome': 'cancelled'}

    def rpc(self, method, params):
        self.sequence += 1
        self.send(id=self.sequence, method=method, params=params)
        text = []
        deadline = time.monotonic() + 600
        while True:
            msg = self.receive(deadline)
            if 'method' not in msg:
                if msg.get('id') != self.sequence or 'error' in msg:
                    raise RuntimeError('ACP protocol')
                return msg['result'], ''.join(text)
            data = msg.get('params', {})
            update = data.get('update', {})
            if update.get('sessionUpdate') == 'agent_message_chunk':
                text.append(update['content'].get('text', ''))
            elif update.get('sessionUpdate') == 'tool_call':
                self.calls[update['toolCallId']] = update
            if 'id' in msg:
                if msg['method'] == 'session/request_permission':
                    start = time.monotonic()
                    self.send(id=msg['id'], result={'outcome': self.permission(data)})
                    deadline += time.monotonic() - start
                else:
                    self.send(id=msg['id'], error={'code': -32601, 'message': 'unsupported'})

    def prompt(self, params):
        result, text = self.rpc('session/prompt', params)
        # 沙箱没有 Code Mode，CLI 会在首轮消息前插入一行警告。
        if text.startswith('Warning: Code Mode is unavailable because '):
            text = text.partition('\n')[2]
        return result, text

    def plans(self, task, latest, count):
        self.rpc('initialize', {'protocolVersion': 1, 'clientCapabilities': {}})
        context = ''
        if '天工坊' in latest:
            context = '天工坊现状：手机单页，历史对话下拉框显示状态和首条消息前32字，另有新建按钮。下方是消息列表、进展及操作区。'
        for i, focus in enumerate(('产品与信息结构', '视觉与布局', '交互与可用性')[:count], 1):
            label = f'{i}/{count} · {focus}'
            self.job.event(text=PROGRESS + '正在生成方案 ' + label)
            session, _ = self.rpc('session/new', {'cwd': '/work', 'mcpServers': []})
            prompt = [{'type': 'text', 'text': (
                f'你是已分配的独立顾问，从{focus}角度仅给一套具体方案，其他顾问由外部调度。'
                '只输出中文纯文本，含做法、取舍和验收点，限300字。不要调用工具、修改文件或返回操作指令。'
                + context + '下面是用户需求：' + latest)}]
            self.attach_image(task, prompt)
            result, text = self.prompt({'sessionId': session['sessionId'], 'prompt': prompt})
            if result.get('stopReason') != 'end_turn' or not text.strip() or len(text) > 8000:
                raise TaskError('方案 ' + label + ' 未完整返回，请重试。')
            self.job.event(text='方案 ' + label + '\n' + text.strip())
        self.job.event(status='planned', text=f'{count} 份方案已返回，未改代码或打包。')

    def run(self, task):
        self.rpc('initialize', {'protocolVersion': 1, 'clientCapabilities': {}})
        session, _ = self.rpc('session/new', {'cwd': '/work', 'mcpServers': []})
        if link_check(task['messages'][-1]['text']):
            self.job.event(text=PROGRESS + '开发机已接收，正在验证 TRAE 回执。')
            nonce = uuid4().hex
            result, text = self.prompt({'sessionId': session['sessionId'], 'prompt': [
                {'type': 'text', 'text': '只读通信自检。不要调用工具，只原样回复这串字符：' + nonce}]})
            if result.get('stopReason') != 'end_turn' or text.strip() != nonce:
                raise TaskError('TRAE 自检回执不匹配，请重新发送「链路自检」。')
            return None
        self.job.event(text=PROGRESS + '初始化完成，正在分析需求。')
        history = [m for m in task['messages'] if not (m['role'] == 'assistant' and m['text'].startswith(PROGRESS))]
        prompt = [{'type': 'text', 'text': INSTRUCTIONS + json.dumps({
            'files': sorted(self.files), 'history': history}, ensure_ascii=False)}]
        self.attach_image(task, prompt)
        for _ in range(80):
            result, text = self.prompt({'sessionId': session['sessionId'], 'prompt': prompt})
            if result['stopReason'] != 'end_turn':
                raise RuntimeError('ACP incomplete')
            try:
                action = json.loads(text.strip().removeprefix('```json').removesuffix('```'))
                kind = action['kind']
            except (ValueError, TypeError, KeyError):
                self.invalid += 1
                if self.invalid > 3:
                    raise TaskError('TRAE 多次返回无法解析的操作，已停止。请说明具体音乐 App 改动；仅检查通信请发送「链路自检」。')
                prompt = [{'type': 'text', 'text': json.dumps({
                    'error': '每轮只返回一个 JSON 对象，kind 只能是 read/edit/single/multi/text/done；可用文件见 files。',
                    'files': sorted(self.files)}, ensure_ascii=False)}]
                continue
            if kind == 'done':
                return action['text'][:8192]
            if kind in ('single', 'multi', 'text'):
                self.invalid = 0
                reply = self.job.ask(kind, action['text'], action.get('options', []))
            else:
                reply = self.file_action(action)
                if isinstance(reply, dict) and reply.get('invalid'):
                    self.invalid += 1
                    reply = reply['invalid']
                    if self.invalid > 3:
                        raise TaskError('TRAE 请求了不支持的操作或文件，已停止。请说明具体音乐 App 改动；仅检查通信请发送「链路自检」。')
                else:
                    self.invalid = 0
            prompt = [{'type': 'text', 'text': json.dumps({'result': reply}, ensure_ascii=False)}]
        raise RuntimeError('ACP turn limit')

    @staticmethod
    def attach_image(task, prompt):
        if task.get('image'):
            mime, data = task['image'].split(';base64,', 1)
            if mime not in ('data:image/png', 'data:image/jpeg', 'data:image/webp') or len(base64.b64decode(data, validate=True)) > 1 << 20:
                raise ValueError('image')
            prompt.append({'type': 'image', 'mimeType': mime[5:], 'data': data})

    def file_action(self, action):
        path = action.get('path')
        kind = action.get('kind')
        files = ', '.join(sorted(self.files))
        if kind not in ('read', 'edit') or not isinstance(path, str) or path not in self.files:
            return {'invalid': f'不支持的操作或文件。只能对以下文件使用 read/edit：{files}'}
        if kind == 'edit' and path in READONLY:
            return {'invalid': f'{path} 为只读文件（天工坊自身通信与页面），不能修改；请改其他文件或返回 done 说明限制。'}
        file = self.files[path]
        source = file.read_text(encoding='utf-8')
        if kind == 'read':
            start = max(0, int(action.get('start', 0)))
            if path not in self.reported_reads and len(self.reported_reads) < 5:
                self.job.event(text=PROGRESS + '已读取 ' + path)
                self.reported_reads.add(path)
            return {'length': len(source), 'content': source[start:start + 16000]}
        old, new = action['old'], action['new']
        if not old or source.count(old) != 1 or old == new:
            return '原片段必须唯一，且内容必须有变化'
        question = f'仅本次替换临时副本 {path}？\n原文：\n{old}\n改为：\n{new}'
        if len(question) > 8192:
            return '替换片段过长，请拆分'
        if not self.job.ask('permission', question):
            return '用户拒绝本次修改'
        file.write_text(source.replace(old, new, 1), encoding='utf-8')
        self.job.event(text=PROGRESS + '已修改 ' + path)
        return '已替换'


def snapshot(work):
    # 只取本地已提交的 music-app；不复制未跟踪文件、仓库元数据或其他目录。
    files = {}
    with subprocess.Popen(['git', 'archive', 'HEAD', 'music-app'], cwd=ROOT, stdout=subprocess.PIPE,
                          env={'PATH': '/usr/bin:/bin'}, stderr=subprocess.DEVNULL) as proc:
        with tarfile.open(fileobj=proc.stdout, mode='r|') as archive:
            for item in archive:
                if item.isdir():
                    continue
                path = Path(item.name)
                if not item.isfile() or path.parts[0] != 'music-app':
                    raise ValueError('invalid snapshot')
                if any(p.startswith('.') for p in path.parts):
                    continue
                file = work / path
                file.parent.mkdir(parents=True, exist_ok=True)
                file.write_bytes(archive.extractfile(item).read())
                rel = '/'.join(path.parts[1:])
                if EDITABLE.fullmatch(rel):
                    files[rel] = file
        proc.stdout.read()
        if proc.wait() or not files:
            raise RuntimeError('snapshot')
    return files


def process(job, task):
    latest = next(m['text'] for m in reversed(task['messages']) if m['role'] == 'user')
    request = re.sub(r'\s+', '', latest).rstrip('！!。?？')
    with tempfile.TemporaryDirectory(prefix='tiangong-') as tmp:
        work, apk = Path(tmp) / 'trial', Path(tmp) / 'trial.apk'
        env = {'HOME': '/home/worker', 'PATH': '/bin', 'LANG': 'C.UTF-8'}
        if re.search(r'(?:给我|给出|提供|设计|出|讨论)(?:[一二两三123]?[套个份种])?(?:改进|设计|优化|解决)?方案$', request):
            agents = re.search(r'(?<!\d)([123一二两三])(?:个?(?:agents?|智能体)|[套个份种]方案)', request, re.I)
            count = int(agents[1].translate(str.maketrans('一二两三', '1223'))) if agents else 1
            work.mkdir()
            with child(acp_command(work), work, env, True) as proc:
                ACP(proc, job, {}).plans(task, latest, count)
            return
        job.event(status='running', text=PROGRESS + '正在准备临时副本。')
        files = snapshot(work)
        before = {k: hashlib.sha256(p.read_bytes()).digest() for k, p in files.items()}
        with child(acp_command(work), work, env, True) as proc:
            summary = ACP(proc, job, files).run(task)
        if summary is None:
            job.event(status='checked', text='任务收发、开发机和 TRAE 回执验证通过。未改代码，未测试打包和下载安装。')
            return
        job.event(status='testing', text=summary)
        if all(hashlib.sha256(p.read_bytes()).digest() == before[k] for k, p in files.items()):
            raise TaskError('没有产生代码改动，未生成测试安装包。请补充具体改动，或发送「链路自检」。')
        job.event(status='building', text=PROGRESS + '开始检查并打包安装包。')
        env = {k: os.environ[k] for k in ('PATH', 'HOME', 'JAVA_HOME', 'ANDROID_HOME', 'ANDROID_SDK_ROOT', 'FLUTTER_BIN', 'LANG') if k in os.environ}
        with child(['/bin/bash', BUILD, work, apk], ROOT, env) as proc:
            deadline = time.monotonic() + 3600
            while proc.poll() is None:
                if time.monotonic() > deadline:
                    raise TimeoutError('build')
                time.sleep(1)
                job.beat()
            if proc.returncode or apk.is_symlink() or not apk.is_file():
                raise RuntimeError('build')
        job.event(text=PROGRESS + '打包完成，准备上传安装包。')
        with apk.open('rb') as stream:
            uploaded = job.api.post(job.task_id + '/apk', stream, job.lease, job.beat)
        if uploaded['status'] != 'ready' or uploaded['id'] != job.task_id:
            raise LostLease
        build = uploaded['builds'][-1]
        if not re.fullmatch('[a-zA-Z0-9_-]+', build['id']):
            raise LostLease
        job.api.pending[job.task_id] = (job.lease, build['id'])


def poll(api):
    api.check_reviews()
    claim = api.post('claim', {})
    task = claim['task']
    if not task:
        return
    job = Job(api, task['id'], claim['lease'])
    try:
        process(job, task)
    except LostLease:
        raise
    except TaskError as exc:
        job.event(status='failed', text=str(exc))
    except Exception as exc:
        # 不外传异常正文、命令输出、凭据或本地路径。
        print('试包失败:', type(exc).__name__, file=sys.stderr)
        job.event(status='failed', text='试包未完成，请检查本机 TRAE 登录、变更授权和构建门禁后重试。')


def main():
    api = API(os.getenv('TIANGONG_API_BASE', ''), os.getenv('TIANGONG_WORKER_TOKEN', '').strip())
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    while True:
        try:
            poll(api)
        except LostLease:
            pass
        except Exception as exc:
            print('轮询中断，稍后重试:', type(exc).__name__, file=sys.stderr)
        time.sleep(HEARTBEAT)


if __name__ == '__main__':
    main()
