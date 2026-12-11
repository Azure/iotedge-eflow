
import http.client
import io
import ipaddress
import socket
import threading
import time
from urllib.parse import urlsplit
from datetime import datetime

from PIL import Image
import numpy as np
import sys

try:
    import cv2
    use_opencv = True
    print("Using OpenCV resizing...")
except:
    use_opencv = False
    print("Using CVS resizing...")
    

filename = 'model.pb'
labels_filename = 'labels.txt'

network_input_size = 0

output_layer = 'loss:0'
input_node = 'Placeholder:0'

graph_def = None
labels = []

def initialize():
    import tensorflow as tf

    global graph_def
    graph_def = tf.compat.v1.GraphDef()
    print('Loading model...',end=''),
    with open(filename, 'rb') as f:
        graph_def.ParseFromString(f.read())
        tf.import_graph_def(graph_def, name='')

    # Retrieving 'network_input_size' from shape of 'input_node'
    with tf.compat.v1.Session() as sess:
        input_tensor_shape = sess.graph.get_tensor_by_name(input_node).shape.as_list()
        
    assert len(input_tensor_shape) == 4
    assert input_tensor_shape[1] == input_tensor_shape[2]

    global network_input_size
    network_input_size = input_tensor_shape[1]
   
    print('Success!')
    print('Loading labels...', end='')
    with open(labels_filename, 'rt') as lf:
        global labels
        labels = [l.strip() for l in lf.readlines()]
    print(len(labels), 'found. Success!')

def log_msg(msg):
    print("{}: {}".format(datetime.now(),msg))

def extract_bilinear_pixel(img, x, y, ratio, xOrigin, yOrigin):
    xDelta = (x + 0.5) * ratio - 0.5
    x0 = int(xDelta)
    xDelta -= x0
    x0 += xOrigin
    if x0 < 0:
        x0 = 0;
        x1 = 0;
        xDelta = 0.0;
    elif x0 >= img.shape[1]-1:
        x0 = img.shape[1]-1;
        x1 = img.shape[1]-1;
        xDelta = 0.0;
    else:
        x1 = x0 + 1;
    
    yDelta = (y + 0.5) * ratio - 0.5
    y0 = int(yDelta)
    yDelta -= y0
    y0 += yOrigin
    if y0 < 0:
        y0 = 0;
        y1 = 0;
        yDelta = 0.0;
    elif y0 >= img.shape[0]-1:
        y0 = img.shape[0]-1;
        y1 = img.shape[0]-1;
        yDelta = 0.0;
    else:
        y1 = y0 + 1;

    #Get pixels in four corners
    bl = img[y0, x0]
    br = img[y0, x1]
    tl = img[y1, x0]
    tr = img[y1, x1]
    #Calculate interpolation
    b = xDelta * br + (1. - xDelta) * bl
    t = xDelta * tr + (1. - xDelta) * tl
    pixel = yDelta * t + (1. - yDelta) * b
    return pixel

def extract_and_resize(img, targetSize):
    determinant = img.shape[1] * targetSize[0] - img.shape[0] * targetSize[1]
    if determinant < 0:
        ratio = float(img.shape[1]) / float(targetSize[1])
        xOrigin = 0
        yOrigin = int(0.5 * (img.shape[0] - ratio * targetSize[0]))
    elif determinant > 0:
        ratio = float(img.shape[0]) / float(targetSize[0])
        xOrigin = int(0.5 * (img.shape[1] - ratio * targetSize[1]))
        yOrigin = 0
    else:
        ratio = float(img.shape[0]) / float(targetSize[0])
        xOrigin = 0
        yOrigin = 0
    resize_image = np.empty((targetSize[0], targetSize[1], img.shape[2]), dtype=np.float32)
    for y in range(targetSize[0]):
        for x in range(targetSize[1]):
            resize_image[y, x] = extract_bilinear_pixel(img, x, y, ratio, xOrigin, yOrigin)
    return resize_image

def extract_and_resize_to_256_square(image):
    h, w = image.shape[:2]
    log_msg("crop_center: " + str(w) + "x" + str(h) +" and resize to " + str(256) + "x" + str(256))
    if use_opencv:
        return cv2.resize(image, (256, 256), interpolation = cv2.INTER_LINEAR)
    else:
        return extract_and_resize(image, (256, 256))

def crop_center(img,cropx,cropy):
    h, w = img.shape[:2]
    startx = max(0, w//2-(cropx//2))
    starty = max(0, h//2-(cropy//2))
    log_msg("crop_center: " + str(w) + "x" + str(h) +" to " + str(cropx) + "x" + str(cropy))
    return img[starty:starty+cropy, startx:startx+cropx]

def resize_down_to_1600_max_dim(image):
    w,h = image.size
    if h < 1600 and w < 1600:
        return image

    new_size = (1600 * w // h, 1600) if (h > w) else (1600, 1600 * h // w)
    log_msg("resize: " + str(w) + "x" + str(h) + " to " + str(new_size[0]) + "x" + str(new_size[1]))
    
    if use_opencv:
        # Convert image to numpy array
        image = convert_to_nparray(image)
        return cv2.resize(image, new_size, interpolation = cv2.INTER_LINEAR)
    else:
        if max(new_size) / max(image.size) >= 0.5:
            method = Image.BILINEAR
        else:
            method = Image.BICUBIC
        image = image.resize(new_size, method)
        return image

class ImageUrlError(ValueError):
    """The image URL cannot be fetched under the sample's network policy."""


MAX_IMAGE_BYTES = 4 * 1024 * 1024
IMAGE_DOWNLOAD_TIMEOUT = 10
IMAGE_DOWNLOAD_TOTAL_TIMEOUT = 30


def _public_address(address: str) -> bool:
    ip = ipaddress.ip_address(address)
    if isinstance(ip, ipaddress.IPv6Address):
        # Exclude transition mechanisms that can conceal an IPv4 destination.
        if ip.ipv4_mapped is not None or ip.sixtofour is not None or ip.teredo is not None:
            return False
        if ip not in ipaddress.ip_network('2000::/3'):
            return False
        # Keep special-use exclusions conservative on the older sample runtime.
        if ip in ipaddress.ip_network('2001::/23') or ip in ipaddress.ip_network('3fff::/20'):
            return False
    elif ip in ipaddress.ip_network('192.0.0.0/24') or ip in ipaddress.ip_network('192.88.99.0/24'):
        return False
    return ip.is_global and not (ip.is_multicast or ip.is_reserved)


def download_image(image_url: str) -> bytes:
    """Fetch one direct public HTTP(S) URL, binding the connection to checked DNS."""
    if not isinstance(image_url, str) or any(ord(char) <= 32 or ord(char) == 127 for char in image_url):
        raise ImageUrlError('Expected an HTTP(S) image URL')
    try:
        url = urlsplit(image_url)
        port = url.port
        host = url.hostname
        if (url.scheme not in ('http', 'https') or not host or url.username is not None
                or url.password is not None or url.fragment or '%' in host or '\\' in image_url):
            raise ValueError('Invalid image URL')
        port = port if port is not None else (443 if url.scheme == 'https' else 80)
        if port not in (80, 443):
            raise ValueError('Only HTTP(S) service ports are supported')
        addresses = socket.getaddrinfo(host, port, type=socket.SOCK_STREAM,
                                       proto=socket.IPPROTO_TCP)
        if not addresses or any(not _public_address(item[4][0]) for item in addresses):
            raise ValueError('Image URL must resolve only to public addresses')
    except (ValueError, OSError) as exc:
        raise ImageUrlError('Expected an HTTP(S) image URL resolving only to public addresses') from exc

    deadline = time.monotonic() + IMAGE_DOWNLOAD_TOTAL_TIMEOUT
    active_socket = [None]

    def remaining_timeout():
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise ImageUrlError('Image download deadline exceeded')
        return min(IMAGE_DOWNLOAD_TIMEOUT, remaining)

    def interrupt_download():
        sock = active_socket[0]
        if sock is not None:
            try:
                # HTTPResponse may retain a file reference after marking the
                # SSLSocket closed. Interrupt its transport, not SSL shutdown.
                socket.SocketType.shutdown(sock, socket.SHUT_RDWR)
            except OSError as exc:
                log_msg('Download deadline socket shutdown: ' + str(exc))
            finally:
                sock.close()

    timer = threading.Timer(IMAGE_DOWNLOAD_TOTAL_TIMEOUT, interrupt_download)
    timer.daemon = True
    timer.start()
    connection_type = http.client.HTTPSConnection if url.scheme == 'https' else http.client.HTTPConnection
    try:
        target = url.path or '/'
        if url.query:
            target += '?' + url.query
        last_error = None
        for family, socktype, proto, _, sockaddr in addresses:
            # Keep Host, TLS SNI and certificate verification tied to the URL,
            # but retry only the already-validated addresses, without new DNS.
            def connect_checked(address, timeout=None, source_address=None):
                sock = socket.socket(family, socktype, proto)
                active_socket[0] = sock
                try:
                    sock.settimeout(remaining_timeout())
                    if source_address:
                        sock.bind(source_address)
                    sock.connect(sockaddr)
                    sock.settimeout(remaining_timeout())
                    return sock
                except (OSError, ImageUrlError):
                    sock.close()
                    raise

            connection = connection_type(host, port, timeout=remaining_timeout())
            connection._create_connection = connect_checked
            try:
                connection.request('GET', target, headers={'Accept': 'image/*'})
                active_socket[0] = connection.sock
                connection.sock.settimeout(remaining_timeout())
                with connection.getresponse() as response:
                    if response.status != 200:
                        raise ImageUrlError('Image URL must return HTTP 200 without redirects')
                    image_bytes = response.read(MAX_IMAGE_BYTES + 1)
                    remaining_timeout()
                    if len(image_bytes) > MAX_IMAGE_BYTES:
                        raise ImageUrlError('Image exceeds the 4 MiB download limit')
                    return image_bytes
            except (OSError, http.client.HTTPException) as exc:
                last_error = exc
            finally:
                connection.close()
                active_socket[0] = None
        raise ImageUrlError('Unable to download image from the resolved addresses') from last_error
    finally:
        timer.cancel()
        timer.join()


def predict_url(imageUrl):
    with Image.open(io.BytesIO(download_image(imageUrl))) as image:
        return predict_image(image)

def convert_to_nparray(image):
    # RGB -> BGR
    log_msg("Convert to numpy array")
    image = np.array(image)
    return image[:, :, (2,1,0)]

def update_orientation(image):
    exif_orientation_tag = 0x0112
    if hasattr(image, '_getexif'):
        exif = image._getexif()
        if exif != None and exif_orientation_tag in exif:
            orientation = exif.get(exif_orientation_tag, 1)
            log_msg('Image has EXIF Orientation: ' + str(orientation))
            # orientation is 1 based, shift to zero based and flip/transpose based on 0-based values
            orientation -= 1
            if orientation >= 4:
                image = image.transpose(Image.TRANSPOSE)
            if orientation == 2 or orientation == 3 or orientation == 6 or orientation == 7:
                image = image.transpose(Image.FLIP_TOP_BOTTOM)
            if orientation == 1 or orientation == 2 or orientation == 5 or orientation == 6:
                image = image.transpose(Image.FLIP_LEFT_RIGHT)
    return image
                
def predict_image(image):
    import tensorflow as tf
        
    log_msg('Predicting image')
    try:
        if image.mode != "RGB":
            log_msg("Converting to RGB")
            image = image.convert("RGB")

        w,h = image.size
        log_msg("Image size: " + str(w) + "x" + str(h))
        
        # Update orientation based on EXIF tags
        image = update_orientation(image)

        # If the image has either w or h greater than 1600 we resize it down respecting
        # aspect ratio such that the largest dimention is 1600
        image = resize_down_to_1600_max_dim(image)

        # Convert image to numpy array
        image = convert_to_nparray(image)
        
        # Crop the center square and resize that square down to 256x256
        resized_image = extract_and_resize_to_256_square(image)

        # Crop the center for the specified network_input_Size
        cropped_image = crop_center(resized_image, network_input_size, network_input_size)

        tf.compat.v1.reset_default_graph()
        tf.import_graph_def(graph_def, name='')

        with tf.compat.v1.Session() as sess:
            prob_tensor = sess.graph.get_tensor_by_name(output_layer)
            predictions, = sess.run(prob_tensor, {input_node: [cropped_image] })
            
            result = []
            for p, label in zip(predictions, labels):
                truncated_probablity = np.float64(round(p,8))
                if truncated_probablity > 1e-8:
                    result.append({
                        'tagName': label,
                        'probability': truncated_probablity,
                        'tagId': '',
                        'boundingBox': None })

            response = { 
                'id': '',
                'project': '',
                'iteration': '',
                'created': datetime.utcnow().isoformat(),
                'predictions': result 
            }

            log_msg("Results: " + str(response))
            return response
            
    except Exception as e:
        log_msg(str(e))
        return 'Error: Could not preprocess image for prediction. ' + str(e)
