"""Exercise the Flask boundary without starting MQTT or an HTTP listener."""
import importlib
import os
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'src'))


class ImageServerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        with patch.dict(os.environ, {'MQTT_IP': 'localhost'}), \
                patch('paho.mqtt.client.Client.connect'), \
                patch('paho.mqtt.client.Client.subscribe'), \
                patch('paho.mqtt.client.Client.loop_start'):
            cls.server = importlib.import_module('image_server')

        @cls.server.app.route('/test-error')
        def test_error():
            raise RuntimeError('private exception details')

    def test_startup_overrides_debug_environment_and_returns_generic_errors(self):
        self.server.app.debug = True
        with patch.dict(os.environ, {'FLASK_DEBUG': '1'}), \
                patch('werkzeug.serving.run_simple') as run_simple:
            self.server.main()
        host, port, app = run_simple.call_args.args
        self.assertEqual((host, port), ('0.0.0.0', 5100))
        self.assertFalse(app.debug)
        self.assertFalse(run_simple.call_args.kwargs['use_debugger'])
        self.assertFalse(run_simple.call_args.kwargs['use_reloader'])
        with app.test_client() as client:
            response = client.get('/test-error')
            self.assertEqual(response.status_code, 500)
            self.assertNotIn(b'private exception details', response.data)
            self.assertNotIn(b'Werkzeug Debugger', response.data)

    def test_feed_serves_jpeg_frames_and_unknown_paths_return_404(self):
        self.server.mqtt.stream_data = {'100': {'live': np.zeros((2, 2, 3), dtype=np.uint8)}}
        with self.server.app.test_client() as client:
            response = client.get('/feed?stream=100', buffered=False)
            try:
                self.assertEqual(response.status_code, 200)
                self.assertEqual(response.mimetype, 'multipart/x-mixed-replace')
                frame = next(response.response)
                self.assertTrue(frame.startswith(b'--frame\r\nContent-Type: image/jpeg\r\n\r\n\xff\xd8'))
            finally:
                response.close()
            self.assertEqual(client.get('/missing').status_code, 404)


if __name__ == '__main__':
    unittest.main()
