# Custom Vision Dockerfile
Exported from customvision.ai.

## Build

```bash
docker build -t <your image name> .
```

### Build ARM container on x64 machine

Export "ARM" Dockerfile from customvision.ai. Then build it using docker buildx command.
```bash
docker buildx build --platform linux/arm/v7 -t <your image name> --load .
```

## Run the container locally
```bash
docker run -p 127.0.0.1:80:80 -d <your image name>
```

## Image resizing
By default, we run manual image resizing to maintain parity with CVS webservice prediction results.
If parity is not required, you can enable faster image resizing by uncommenting the lines installing OpenCV in the Dockerfile.

Then use your favorite tool to connect to the end points.

POST http://127.0.0.1/image with multipart/form-data using the imageData key
e.g
    curl -X POST http://127.0.0.1/image -F imageData=@some_file_name.jpg

POST http://127.0.0.1/image with application/octet-stream
e.g.
    curl -X POST http://127.0.0.1/image -H "Content-Type: application/octet-stream" --data-binary @some_file_name.jpg

POST http://127.0.0.1/url with a json body of { "url": "<test url here>" }
e.g.
    curl -X POST http://127.0.0.1/url -d '{ "url": "<test url here>" }'

For information on how to use these files to create and deploy through AzureML check out the readme.txt in the azureml directory.

## URL input policy and compatibility

URL prediction supports direct HTTP(S) images on public Internet addresses and
ports 80 or 443. DNS answers must all be public; the socket connects to a checked
address, while HTTPS still verifies the original hostname. Environment proxies
are not used. Redirects, credentials in URLs, local files, private/internal hosts,
nonstandard ports, and downloads larger than 4 MiB are not supported. Requests
use a 10-second socket timeout and a shared 30-second network deadline after DNS
resolution, including fallback through the validated address list, TLS, response
headers, and body. Failed connections are closed before trying the next address;
DNS is not repeated and redirects are not followed. Use the final image URL
instead of a redirect. DNS resolution itself uses the operating system resolver.
The Flask URL routes return HTTP 400 for policy/download failures and HTTP 500
for other processing failures. AzureML returns an error string for a rejected URL.

If an image is hosted on an internal service, fetch it in your trusted client
and submit its bytes to /image (or the base64 image field for AzureML). The
sample's UWP processing module already posts image bytes to /image, unchanged.
Network egress restrictions remain recommended as defense in depth.

## Boundary regression tests

From this directory, install tests/requirements.txt into an isolated Python
environment, then run:

    python -m unittest discover -s tests -v

The test requirements select Python-3.7-compatible Flask, Werkzeug, Pillow, and
NumPy versions on the sample's older runtime, and separate versions on newer
Python. These boundary-test dependencies do not change production image pins.

Tests exercise the production downloader, Flask routes, and AzureML entry point
with real Flask/Pillow processing. DNS/socket/TLS transport and model inference
are mocked; TensorFlow, a model execution, container deployment, and EFLOW device
integration are not tested. No TensorFlow stub or ML-stack installation is needed
because TensorFlow loads when model initialization/inference is requested.
