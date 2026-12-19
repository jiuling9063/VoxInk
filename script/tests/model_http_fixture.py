"""Local-only wire fixture for CloudModelWireTests; no model or account needed."""
from base64 import b64decode
from email.parser import BytesParser
from email.policy import default
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json


def verify_audio(encoded, *, data_uri):
    if data_uri:
        header, encoded = encoded.split(',', 1)
        assert header == 'data:audio/wav;base64'
    audio = b64decode(encoded, validate=True)
    assert audio[:4] == b'RIFF' and audio[8:12] == b'WAVE'


class Handler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    disable_nagle_algorithm = True

    def log_message(self, *args):
        pass  # Never log requests, credentials or audio.

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get('Content-Length', '0')))
        if '/redirect/' in self.path:
            self.send_response(307)
            self.send_header('Location', '/unexpected-redirect-target')
            self.send_header('Content-Length', '0')
            self.end_headers()
            return
        if self.path == '/v1/connection':
            self.send_response(200)
            self.send_header('Content-Length', '0')
            self.send_header('X-Fixture-Port', str(self.client_address[1]))
            self.send_header('Set-Cookie', 'fixture=1; Path=/')
            if self.headers.get('Cookie') or self.headers.get('Authorization'):
                self.send_header('X-Fixture-Has-Credentials', 'yes')
            self.end_headers()
            return
        if self.headers.get('Authorization') != 'Bearer wire-fixture':
            self.send_error(401)
            return
        try:
            if self.path == '/v1/chat/completions':
                request = json.loads(body)
                assert request['model'] == 'test-model' and request['stream'] is False
                content = request['messages'][-1]['content']
                if isinstance(content, list):
                    part = next(item for item in content if item['type'] == 'input_audio')['input_audio']
                    if 'asr_options' in request:
                        assert request['asr_options'] == {'language': 'yue'} and len(content) == 1
                        verify_audio(part['data'], data_uri=True)
                    else:
                        assert part['format'] == 'wav'
                        verify_audio(part['data'], data_uri=False)
                    text = '明天开会'
                else:
                    text = json.loads(content)['source'].rstrip('。') + '。'
                result = {'choices': [{'finish_reason': 'stop', 'message': {'content': text}}]}
            elif self.path == '/v1/responses':
                request = json.loads(body)
                assert request['model'] == 'test-model' and request['stream'] is False
                assert request['store'] is False and 'reasoning' not in request
                content = request['input'][-1]['content']
                if isinstance(content, list):
                    part = next(item for item in content if item['type'] == 'input_audio')
                    verify_audio(part['audio_url'], data_uri=True)
                    text = '明天开会'
                else:
                    text = json.loads(content)['source'].rstrip('。') + '。'
                result = {'status': 'completed', 'output': [
                    {'type': 'message', 'role': 'assistant', 'content': [{'type': 'output_text', 'text': text}]}
                ]}
            elif self.path == '/v1/audio/transcriptions':
                message = BytesParser(policy=default).parsebytes(
                    ('Content-Type: ' + self.headers['Content-Type'] + '\r\nMIME-Version: 1.0\r\n\r\n').encode() + body)
                fields = {part.get_param('name', header='content-disposition'): part.get_payload(decode=True) for part in message.iter_parts()}
                assert fields['model'] == b'test-model'
                assert fields['response_format'] == b'json' and fields['language'] == b'en'
                assert fields['file'][:4] == b'RIFF' and fields['file'][8:12] == b'WAVE'
                result = {'text': 'File transcription fixture.'}
            else:
                self.send_error(404)
                return
        except (KeyError, ValueError, AssertionError, TypeError, StopIteration):
            self.send_error(400)
            return
        data = json.dumps(result, ensure_ascii=False).encode()
        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)


if __name__ == '__main__':
    server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
    print(f'http://127.0.0.1:{server.server_port}/v1', flush=True)
    server.serve_forever()
