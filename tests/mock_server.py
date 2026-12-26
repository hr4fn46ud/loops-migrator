#!/usr/bin/env python3
"""Minimal Loops server for the integration tests.

Mirrors the behaviour of Loops 1.0.0-beta.15 that matters to the migrator:
Studio pagination, media URLs, and the validation rules of the upload endpoint.
"""

import json
import os
import re
import struct
import sys
import zlib
from http.server import BaseHTTPRequestHandler
from socketserver import ThreadingTCPServer
from urllib.parse import parse_qs, urlparse

port_path, log_path = sys.argv[1:3]
TOKEN = 'tok"en\\1'
VIDEO = b"\0" * 300000


def png(width, height):
    def chunk(kind, data):
        return (struct.pack(">I", len(data)) + kind + data
                + struct.pack(">I", zlib.crc32(kind + data)))
    rows = (b"\0" + b"\x40\x80\xc0" * width) * height
    return (b"\x89PNG\r\n\x1a\n"
            + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


def image_size(data):
    if data.startswith(b"\x89PNG"):
        return struct.unpack(">II", data[16:24])
    if data.startswith(b"\xff\xd8"):
        position = 2
        while position < len(data):
            marker = data[position + 1]
            length = struct.unpack(">H", data[position + 2:position + 4])[0]
            if marker in (0xC0, 0xC1, 0xC2):
                height, width = struct.unpack(">HH", data[position + 5:position + 9])
                return width, height
            position += 2 + length
    return None


THUMBNAILS = {"portrait.png": png(720, 1280), "square.png": png(300, 300)}


def studio_post(number):
    post = {"id": str(number), "status": "published", "caption": "Post %d" % number,
            "media": {"src_url": "/media/%d.mp4" % number, "thumbnail": "/media/portrait.png"}}
    if number == 3:
        post["media"]["thumbnail"] = "/media/square.png"
    if number == 4:
        post["media"]["thumbnail"] = "/storage/videos/video-placeholder.jpg"
    if number == 21:
        post.update(status="scheduled",
                    media={"src_url": None, "thumbnail": "/media/portrait.png"})
    return post


POSTS = [studio_post(number) for number in range(21, 0, -1)]


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass

    def reply(self, status, body, content_type="application/json"):
        data = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def authorized(self):
        if self.headers.get("Authorization") == "Bearer " + TOKEN:
            return True
        self.reply(401, {"message": "Unauthenticated."})
        return False

    def do_GET(self):
        url = urlparse(self.path)
        if url.path.startswith("/media/"):
            if self.headers.get("Authorization"):
                self.reply(400, {"message": "Token sent to the media host"})
                return
            name = os.path.basename(url.path)
            if name == "login-page.mp4":
                self.reply(200, b"<html>Please sign in</html>", "text/html; charset=UTF-8")
            elif name.endswith(".mp4"):
                self.reply(200, VIDEO, "video/mp4")
            else:
                self.reply(200, THUMBNAILS[name], "image/png")
        elif not self.authorized():
            return
        elif url.path == "/api/v1/account/info/self":
            self.reply(200, {"data": {"id": "7", "username": "alice"}})
        elif url.path == "/api/v1/config":
            self.reply(200, {"app": {"software": "loops", "version": "1.0.0-beta.15"},
                             "media": {"max_video_size": 40, "allowed_video_formats": ["mp4"]}})
        elif url.path == "/api/v1/studio/posts":
            start = int(parse_qs(url.query).get("cursor", ["0"])[0])
            end = start + 20
            self.reply(200, {"data": POSTS[start:end],
                             "meta": {"next_cursor": str(end) if end < len(POSTS) else None,
                                      "total_videos": len(POSTS)}})
        elif url.path == "/api/v1/video/2":
            self.reply(404, {"message": "Resource not available"})
        elif url.path.startswith("/api/v1/video/"):
            post = studio_post(int(os.path.basename(url.path)))
            post.update(lang="de", permissions={"can_comment": True, "can_download": False})
            self.reply(200, {"data": post})
        else:
            self.reply(404, {"message": "Not found"})

    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        if not self.authorized():
            return
        boundary = self.headers["Content-Type"].split("boundary=")[1].strip('"').encode()
        fields, files = {}, {}
        for part in body.split(b"--" + boundary)[1:-1]:
            head, value = part[2:-2].split(b"\r\n\r\n", 1)
            name = re.search(rb'name="([^"]+)"', head).group(1).decode()
            if b"filename=" in head:
                files[name] = value
            else:
                fields[name] = value.decode()
        errors = {}
        if len(files.get("video", b"")) < 250 * 1024:
            errors["video"] = ["The video field must be at least 250 kilobytes."]
        size = image_size(files["thumbnail"]) if "thumbnail" in files else None
        if "thumbnail" in files and size != (1080, 1920):
            errors["thumbnail"] = ["The thumbnail field has invalid image dimensions."]
        if errors:
            self.reply(422, {"message": next(iter(errors.values()))[0], "errors": errors})
            return
        with open(log_path, "a", encoding="utf-8") as log:
            log.write(json.dumps({"caption": fields["description"], "lang": fields.get("lang"),
                                  "comments": fields["comment_state"], "thumbnail": size}) + "\n")
        self.reply(200, {"data": [], "error": {"code": "ok"}})


# Not HTTPServer: its host name lookup can take many seconds on macOS.
ThreadingTCPServer.daemon_threads = True
server = ThreadingTCPServer(("127.0.0.1", 0), Handler)
with open(port_path + ".tmp", "w", encoding="ascii") as output:
    output.write(str(server.server_address[1]))
os.replace(port_path + ".tmp", port_path)
server.serve_forever()
