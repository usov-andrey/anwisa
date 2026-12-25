"""A small Telegram Bot API: private chats of bots with people and with each other."""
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
        self.chats, self.silent = {}, set()   # chat ID or @bot -> messages; bots that wait for Start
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

    def token(self, bot):
        return next(token for token, ident in self.bots.items() if ident == bot)

    def person(self, sender, text=None, bot=None, **extra):
        with self.lock:
            self.number += 1
            self.silent.discard(bot)
            message = {'message_id': self.number, 'chat': {'id': sender, 'type': 'private'},
                       'from': {'id': sender, 'is_bot': False}, **({'text': text} if text else {}), **extra}
            self.update(self.token(bot), message=message)
            return message

    def press(self, message, sender, index):
        token = self.token(message['from']['id'])
        data = message['reply_markup']['inline_keyboard'][index][0]['callback_data']
        with self.lock:
            self.update(token, callback_query={'id': '1', 'from': {'id': sender}, 'message': message, 'data': data})

    def call(self, token, method, values):
        bot = self.bots.get(token)
        if not bot:
            return 401, {'ok': False, 'description': 'Unauthorized'}
        if method.startswith('send') and bot in self.silent:
            return 403, {'ok': False, 'description': 'bot was not started'}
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
        if method == 'getManagedBotToken':
            return self.token(values['user_id'])
        if method == 'replaceManagedBotToken':
            bot = values['user_id']
            self.updates[f'token-new-{bot}'] = self.updates.pop(self.token(bot))
            del self.bots[self.token(bot)]
            self.bots[f'token-new-{bot}'] = bot
            return self.token(bot)
        if method == 'getFile':
            return {'file_path': values['file_id']}
        chat = str(values.get('chat_id', 0))
        chat = chat if chat.startswith('@') else int(chat)
        messages = self.chats.setdefault(chat, {})
        if method.startswith('send'):
            self.number += 1
            other = chat if isinstance(chat, int) else int(chat[4:])
            message = {'message_id': self.number, 'chat': {'id': other, 'type': 'private'},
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
            if chat != other:                         # the other bot sees the chat under the sender's ID
                self.update(self.token(other), message={**message, 'chat': {'id': bot, 'type': 'private'}})
            return message
        if method in ('editMessageText', 'editMessageCaption'):
            message = messages[values['message_id']]
            message.update({key: values[key] for key in ('text', 'caption') if key in values})
            message.pop('reply_markup', None)
            return message
        if method == 'deleteMessage':
            messages.pop(values['message_id'], None)
        return True
