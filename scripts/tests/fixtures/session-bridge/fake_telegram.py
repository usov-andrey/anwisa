"""A small Telegram Bot API: bots and people in a shared group and in private chats (positive IDs)."""
import contextlib
import http.server
import json
import re
import threading
import time


class FakeTelegram:
    def __init__(self, bots):
        self.bots = bots                      # token -> bot ID
        self.updates = {token: [] for token in bots}
        self.chats, self.admins = {}, {}      # chat ID -> messages; chat ID -> administrator IDs
        self.calls, self.failures, self.files = [], [], {}
        self.number, self.lock = 100, threading.Condition()
        fake = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def do_GET(self):
                return self.answer(200, fake.files[self.path.split('/', 3)[3]])

            def do_POST(self):
                data = self.rfile.read(int(self.headers.get('Content-Length', 0)))
                match = re.fullmatch(r'/bot([^/]+)/(.+)', self.path)
                if 'multipart' in (self.headers.get('Content-Type') or ''):
                    values = fake.multipart(data, self.headers['Content-Type'])
                else:
                    values = json.loads(data or b'{}')
                status, result = fake.call(match[1], match[2], values)
                return self.answer(status, json.dumps(result).encode())

            def answer(self, status, body):
                self.send_response(status)
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
                with contextlib.suppress(ConnectionError):   # a stopped bridge does not wait for the answer
                    self.wfile.write(body)

        self.server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        self.base = f'http://127.0.0.1:{self.server.server_port}'
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    @staticmethod
    def multipart(data, header):
        edge, values = header.split('boundary=')[1].encode(), {}
        for part in data.split(b'--' + edge)[1:-1]:
            head, _, body = part.strip(b'\r\n').partition(b'\r\n\r\n')
            name = re.search(rb'name="([^"]+)"', head)[1].decode()
            file = re.search(rb'filename="([^"]+)"', head)
            values[name] = (file[1].decode(), body) if file else body.decode()
        return values

    def update(self, token, **content):
        self.number += 1
        self.updates[token].append({'update_id': self.number, **content})
        self.lock.notify_all()

    def spread(self, message, sender):
        """Every other bot of the chat sees it: administrators in Bot-to-Bot Communication Mode."""
        for token, ident in self.bots.items():
            if ident != sender:
                self.update(token, message=message)

    def person(self, chat, sender, text=None, bot=None, **extra):
        with self.lock:
            self.number += 1
            message = {'message_id': self.number, 'chat': {'id': chat, 'type': 'private' if bot else 'supergroup'},
                       'from': {'id': sender, 'is_bot': False}, **({'text': text} if text else {}), **extra}
            if bot:                                   # a private chat: only this bot sees it
                self.update(next(token for token, ident in self.bots.items() if ident == bot), message=message)
            else:
                self.spread(message, sender)
            return message

    def press(self, message, sender, index):
        token = next(key for key, ident in self.bots.items() if ident == message['from']['id'])
        data = message['reply_markup']['inline_keyboard'][index][0]['callback_data']
        with self.lock:
            self.update(token, callback_query={'id': '1', 'from': {'id': sender}, 'message': message, 'data': data})

    def call(self, token, method, values):
        bot = self.bots.get(token)
        if not bot:
            return 401, {'ok': False, 'description': 'Unauthorized'}
        with self.lock:
            if method == 'getUpdates':
                offset, end = values.get('offset', 0), time.time() + values.get('timeout', 0)
                while True:
                    self.updates[token] = [item for item in self.updates[token] if item['update_id'] >= offset]
                    if self.updates[token] or time.time() >= end:
                        return 200, {'ok': True, 'result': self.updates[token][:values.get('limit', 100)]}
                    self.lock.wait(max(0.01, end - time.time()))
            self.calls.append((bot, method, values))
            if self.failures and self.failures[0][0] == method:
                return self.failures.pop(0)[1]
            return 200, {'ok': True, 'result': self.result(bot, method, values)}

    def result(self, bot, method, values):
        if method == 'getMe':
            return {'id': bot, 'username': f'bot{bot}'}
        if method == 'getChatMember':
            admin = values['user_id'] in self.admins.get(values['chat_id'], ())
            return {'status': 'administrator' if admin else 'member'}
        if method == 'getFile':
            return {'file_path': values['file_id']}
        messages = self.chats.setdefault(int(values.get('chat_id', 0)), {})
        if method.startswith('send'):
            self.number += 1
            message = {'message_id': self.number, 'chat': {'id': int(values['chat_id']), 'type': 'supergroup'},
                       'from': {'id': bot, 'is_bot': True}}
            message.update({key: values[key] for key in ('text', 'caption') if key in values})
            if values.get('reply_markup'):
                markup = values['reply_markup']
                message['reply_markup'] = json.loads(markup) if isinstance(markup, str) else markup
            for kind in ('document', 'photo', 'video'):
                if kind in values:
                    name, data = values[kind]
                    self.files[f'file{self.number}'] = data
                    item = {'file_id': f'file{self.number}', 'file_name': name}
                    message[kind] = [item] if kind == 'photo' else item
            messages[self.number] = message
            if message['chat']['id'] < 0:
                self.spread(message, bot)
            return message
        if method in ('editMessageText', 'editMessageCaption'):
            message = messages[values['message_id']]
            message.update({key: values[key] for key in ('text', 'caption') if key in values})
            message.pop('reply_markup', None)
            return message
        if method == 'deleteMessage':
            messages.pop(values['message_id'], None)
        return True
