"""Boundary tests: real Flask/Pillow, mocked network transport and model inference."""
import base64
from contextlib import contextmanager
import io
import json
from pathlib import Path
import socket
import sys
import threading
import time
import unittest
from unittest.mock import Mock, patch

from PIL import Image

MODULE = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(MODULE / 'azureml'))
sys.path.insert(0, str(MODULE / 'app'))
import predict
import app
import score


def image_bytes():
    output = io.BytesIO()
    Image.new('RGB', (2, 2), 'red').save(output, format='PNG')
    return output.getvalue()


def dns_answer(address):
    family = socket.AF_INET6 if ':' in address else socket.AF_INET
    sockaddr = (address, 443, 0, 0) if family == socket.AF_INET6 else (address, 443)
    return (family, socket.SOCK_STREAM, socket.IPPROTO_TCP, '', sockaddr)


@contextmanager
def public_response(status=200, data=None, addresses=None):
    # Real http.client serializes the request and parses this raw HTTP response.
    body = image_bytes() if data is None else data
    transport = Mock()
    transport.makefile.return_value = io.BytesIO(
        ('HTTP/1.1 {} Result\r\nContent-Length: {}\r\n'
         'Location: http://127.0.0.1/private\r\n\r\n'.format(status, len(body))).encode('ascii') + body)
    tls = Mock()
    tls.wrap_socket.return_value = transport
    with patch('predict.socket.getaddrinfo', return_value=addresses or [dns_answer('93.184.215.14')]) as dns, \
            patch('predict.socket.socket', return_value=transport) as create_socket, \
            patch('http.client.ssl._create_default_https_context', return_value=tls):
        yield transport, dns, create_socket, tls


class DownloadTests(unittest.TestCase):
    def test_https_connects_to_checked_address_and_preserves_hostname(self):
        with public_response() as (transport, dns, create_socket, tls):
            self.assertEqual(predict.download_image('https://images.example/picture.png?q=1'), image_bytes())
        dns.assert_called_once_with('images.example', 443, type=socket.SOCK_STREAM, proto=socket.IPPROTO_TCP)
        create_socket.assert_called_once_with(socket.AF_INET, socket.SOCK_STREAM, socket.IPPROTO_TCP)
        transport.connect.assert_called_once_with(('93.184.215.14', 443))
        self.assertTrue(all(0 < call[0][0] <= predict.IMAGE_DOWNLOAD_TIMEOUT
                            for call in transport.settimeout.call_args_list))
        tls.wrap_socket.assert_called_once_with(transport, server_hostname='images.example')
        request = b''.join(call[0][0] for call in transport.sendall.call_args_list)
        self.assertIn(b'GET /picture.png?q=1 HTTP/1.1', request)
        self.assertIn(b'Host: images.example', request)
        transport.close.assert_called_once()

    def test_failed_first_address_falls_back_without_repeating_dns(self):
        failed = Mock()
        failed.connect.side_effect = OSError('unreachable')
        answers = [dns_answer('2606:4700:4700::1111'), dns_answer('93.184.215.14')]
        with public_response(addresses=answers) as (transport, dns, _, tls), \
                patch('predict.socket.socket', side_effect=[failed, transport]):
            self.assertEqual(predict.download_image('https://images.example/a'), image_bytes())
        failed.connect.assert_called_once_with(('2606:4700:4700::1111', 443, 0, 0))
        failed.close.assert_called_once()
        transport.connect.assert_called_once_with(('93.184.215.14', 443))
        transport.close.assert_called_once()
        self.assertEqual(dns.call_count, 1)
        tls.wrap_socket.assert_called_once_with(transport, server_hostname='images.example')

    def test_tls_failure_closes_first_connection_before_next_address(self):
        import ssl
        failed = Mock()
        answers = [dns_answer('93.184.215.13'), dns_answer('93.184.215.14')]
        with public_response(addresses=answers) as (transport, dns, _, tls), \
                patch('predict.socket.socket', side_effect=[failed, transport]):
            tls.wrap_socket.side_effect = [ssl.SSLCertVerificationError('rejected'), transport]
            self.assertEqual(predict.download_image('https://images.example/a'), image_bytes())
        failed.close.assert_called_once()
        transport.close.assert_called_once()
        self.assertEqual(dns.call_count, 1)
        self.assertEqual(tls.wrap_socket.call_count, 2)
        self.assertTrue(all(call[1]['server_hostname'] == 'images.example'
                            for call in tls.wrap_socket.call_args_list))

    def test_all_addresses_fail_once_and_all_sockets_close(self):
        failed = [Mock(), Mock(), Mock()]
        answers = [dns_answer('93.184.215.' + str(number)) for number in (12, 13, 14)]
        for transport in failed:
            transport.connect.side_effect = TimeoutError('timed out')
        with public_response(addresses=answers) as (_, dns, _, _), \
                patch('predict.socket.socket', side_effect=failed):
            with self.assertRaises(predict.ImageUrlError):
                predict.download_image('https://images.example/a')
        self.assertEqual(dns.call_count, 1)
        for transport, answer in zip(failed, answers):
            transport.connect.assert_called_once_with(answer[4])
            transport.close.assert_called_once()

    def test_shared_deadline_stops_fallback_without_resetting_budget(self):
        failed = Mock()
        clock = [0]
        def timeout(address):
            clock[0] = predict.IMAGE_DOWNLOAD_TOTAL_TIMEOUT + 1
            raise TimeoutError('timed out')
        failed.connect.side_effect = timeout
        answers = [dns_answer('93.184.215.13'), dns_answer('93.184.215.14')]
        with public_response(addresses=answers), \
                patch('predict.time.monotonic', side_effect=lambda: clock[0]), \
                patch('predict.socket.socket', return_value=failed) as create_socket:
            with self.assertRaisesRegex(predict.ImageUrlError, 'deadline'):
                predict.download_image('https://images.example/a')
        self.assertEqual(create_socket.call_count, 1)
        failed.close.assert_called_once()

    def test_deadline_interrupts_a_stalled_http_response(self):
        interrupted = threading.Event()
        class StalledResponse(io.BytesIO):
            def readline(self, *args):
                if not interrupted.wait(1):
                    raise AssertionError('download deadline did not interrupt response')
                raise OSError('interrupted')
        with public_response() as (transport, _, _, _), \
                patch('predict.IMAGE_DOWNLOAD_TOTAL_TIMEOUT', 0.02), \
                patch('predict.socket.SocketType') as socket_type:
            transport.makefile.return_value = StalledResponse()
            socket_type.shutdown.side_effect = lambda sock, how: interrupted.set()
            started = time.monotonic()
            with self.assertRaises(predict.ImageUrlError):
                predict.download_image('https://images.example/a')
            self.assertLess(time.monotonic() - started, 1)
            socket_type.shutdown.assert_called_once_with(transport, socket.SHUT_RDWR)
            self.assertTrue(transport.close.called)

    def test_http_and_public_ipv6_are_supported_without_proxy(self):
        address = '2606:4700:4700::1111'
        with public_response(addresses=[dns_answer(address)]) as (transport, dns, _, tls), \
                patch.dict('os.environ', {'http_proxy': 'http://127.0.0.1:8888'}):
            self.assertEqual(predict.download_image('http://images.example:443/a'), image_bytes())
        transport.connect.assert_called_once_with((address, 443, 0, 0))
        tls.wrap_socket.assert_not_called()
        self.assertEqual(dns.call_count, 1)

    def test_rejects_nonpublic_and_mixed_dns_answers_before_connecting(self):
        blocked = ['127.0.0.1', '10.0.0.1', '172.16.0.1', '192.168.1.1',
                   '169.254.169.254', '0.0.0.0', '100.64.0.1', '224.0.0.1',
                   '240.0.0.1', '192.0.0.8', '192.88.99.1', '192.0.2.1',
                   '::1', '::', 'fc00::1', 'fe80::1', 'ff02::1', '2001:db8::1',
                   '::ffff:127.0.0.1', '64:ff9b::a00:1', '2002:7f00:1::',
                   '2001:20::1', '3fff::1']
        for address in blocked:
            for answers in ([dns_answer(address)], [dns_answer('93.184.215.14'), dns_answer(address)]):
                with self.subTest(address=address, mixed=len(answers) > 1), \
                        patch('predict.socket.getaddrinfo', return_value=answers), \
                        patch('predict.socket.socket') as connect:
                    with self.assertRaises(predict.ImageUrlError):
                        predict.download_image('https://images.example/test')
                    connect.assert_not_called()

    def test_denies_unsafe_syntax_before_dns(self):
        for url in ('file:///etc/hosts', 'ftp://example.com/image', 'data:image/png;base64,abc',
                    'https://user:pass@example.com/a', 'https://example.com:8080/a',
                    'https://example.com:0/a', 'https://example.com/#fragment',
                    'https://[fe80::1%25eth0]/a', 'https://example.com\\@127.0.0.1/a',
                    'https://example.com/\r\nX-Test: value', '', None, 42):
            with self.subTest(url=url), patch('predict.socket.getaddrinfo') as dns:
                with self.assertRaises(predict.ImageUrlError):
                    predict.download_image(url)
                dns.assert_not_called()

    def test_numeric_loopback_spellings_are_denied_with_real_resolution(self):
        for host in ('127.0.0.1', '127.1', '2130706433', '0x7f000001', '[::1]'):
            with self.subTest(host=host), patch('predict.socket.socket') as transport:
                with self.assertRaises(predict.ImageUrlError):
                    predict.download_image('http://{}/image'.format(host))
                transport.assert_not_called()

    def test_redirects_and_error_responses_are_not_followed(self):
        for status in (301, 302, 307, 308, 404, 500):
            with self.subTest(status=status), public_response(status=status) as (transport, dns, _, _):
                with self.assertRaises(predict.ImageUrlError):
                    predict.download_image('https://images.example/image')
                self.assertEqual(dns.call_count, 1)
                self.assertEqual(transport.connect.call_count, 1)
                transport.close.assert_called_once()

    def test_download_size_limit(self):
        with public_response(data=b'a' * predict.MAX_IMAGE_BYTES):
            self.assertEqual(len(predict.download_image('https://images.example/a')), predict.MAX_IMAGE_BYTES)
        with public_response(data=b'a' * (predict.MAX_IMAGE_BYTES + 1)):
            with self.assertRaises(predict.ImageUrlError):
                predict.download_image('https://images.example/a')

    def test_dns_and_connect_failures_are_reported_and_sockets_closed(self):
        with patch('predict.socket.getaddrinfo', side_effect=socket.gaierror('failed')):
            with self.assertRaises(predict.ImageUrlError):
                predict.download_image('https://images.example/a')
        with public_response() as (transport, _, _, _):
            transport.connect.side_effect = TimeoutError('timed out')
            with self.assertRaises(predict.ImageUrlError):
                predict.download_image('https://images.example/a')
            transport.close.assert_called_once()

    def test_tls_verification_failures_do_not_fall_back_to_http(self):
        import ssl
        with public_response() as (transport, dns, _, tls):
            tls.wrap_socket.side_effect = ssl.SSLCertVerificationError('certificate rejected')
            with self.assertRaises(predict.ImageUrlError):
                predict.download_image('https://images.example/a')
            self.assertEqual(dns.call_count, 1)
            transport.close.assert_called_once()


class PredictionEntryPointTests(unittest.TestCase):
    def setUp(self):
        self.client = app.app.test_client()
        self.prediction = {'predictions': [{'tagName': 'fruit', 'probability': 1.0}]}

    def test_url_route_decodes_downloaded_image_and_returns_prediction(self):
        def inference(image):
            self.assertEqual(image.size, (2, 2))
            self.assertEqual(image.getpixel((0, 0)), (255, 0, 0))
            return self.prediction
        with public_response(), patch('predict.predict_image', side_effect=inference):
            result = self.client.post('/url', json={'url': 'https://images.example/a'})
        self.assertEqual(result.status_code, 200)
        self.assertEqual(result.get_json(), self.prediction)

    def test_url_route_denies_internal_addresses_and_malformed_requests(self):
        with patch('predict.socket.getaddrinfo', return_value=[dns_answer('127.0.0.1')]), \
                patch('predict.socket.socket') as transport:
            for path in ('/url', '/project/url', '/project/url/nostore',
                         '/project/classify/iterations/version/url',
                         '/project/detect/iterations/version/url/nostore'):
                response = self.client.post(path, json={'url': 'https://internal.example/a'})
                self.assertEqual(response.status_code, 400)
                self.assertIn('Invalid image URL', response.get_json()['error'])
            transport.assert_not_called()
        for body in ('{}', '{', '{"url": 42}', '[]'):
            self.assertEqual(self.client.post('/url', data=body).status_code, 400)

    def test_url_route_reports_processing_failure_with_500(self):
        with public_response(data=b'not an image'):
            self.assertEqual(self.client.post('/url', json={'url': 'https://images.example/a'}).status_code, 500)

    def test_image_bytes_route_does_not_fetch_url(self):
        with patch('app.predict_image', return_value=self.prediction) as inference, \
                patch('predict.socket.getaddrinfo') as dns:
            response = self.client.post('/image', data=image_bytes(), content_type='application/octet-stream')
            self.assertEqual(response.status_code, 200)
            self.assertEqual(response.get_json(), self.prediction)
            self.assertEqual(inference.call_args[0][0].size, (2, 2))
            dns.assert_not_called()

    def test_azureml_url_and_base64_keep_response_contract(self):
        with public_response(), patch('predict.predict_image', return_value=self.prediction):
            self.assertEqual(score.run(json.dumps({'url': 'https://images.example/a'})), self.prediction)
        with patch('predict.socket.getaddrinfo', return_value=[dns_answer('169.254.169.254')]), \
                patch('predict.socket.socket') as transport:
            result = score.run(json.dumps({'url': 'http://metadata.example/a'}))
            self.assertIn('Invalid image URL', result)
            transport.assert_not_called()
        encoded = base64.b64encode(image_bytes()).decode('ascii')
        with patch('score.predict_image', return_value=self.prediction) as inference, \
                patch('predict.socket.getaddrinfo') as dns:
            for image in (encoded, "b'{}'".format(encoded)):
                self.assertEqual(score.run(json.dumps({'image': image})), self.prediction)
                self.assertEqual(inference.call_args[0][0].size, (2, 2))
            dns.assert_not_called()


if __name__ == '__main__':
    unittest.main()
