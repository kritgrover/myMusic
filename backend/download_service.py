import os
import subprocess
import re
import json
import math
import platform
import shutil
import csv
import time
from pathlib import Path
from datetime import timedelta
from concurrent.futures import Future, ThreadPoolExecutor, as_completed
from threading import Lock
from mutagen.easyid3 import EasyID3
from mutagen.mp4 import MP4, MP4Tags
from source_security import VIDEO_ID, youtube_url, search_query, streaming_target
from urllib.parse import urlsplit
import uuid
import tempfile
import signal


class DownloadCancelled(RuntimeError):
    """A cooperative cancellation stopped an unfinished download."""


class DownloadService:
    _STREAM_URL_TTL = 120
    _STREAM_URL_LIMIT = 32

    def __init__(self, output_dir="downloads"):
        self.output_dir = output_dir
        os.makedirs(output_dir, exist_ok=True)
        self._init_executables()
        self._js_runtime = self._find_js_runtime()
        self._stream_lock = Lock()
        self._stream_urls = {}
        self._pending_streams = {}

    @staticmethod
    def _find_js_runtime():
        """Discover a local YouTube challenge runtime once per service instance."""
        for runtime in ("deno", "node"):
            executable = shutil.which(runtime)
            if executable:
                return f"{runtime}:{os.path.abspath(executable)}"
        return None
    
    def _init_executables(self):
        """Initialize paths to yt-dlp and ffmpeg"""
        import sys
        
        if platform.system() == "Darwin":
            self.ffmpeg_exe = shutil.which("ffmpeg") or "ffmpeg"
            self.yt_dlp_exe = shutil.which("yt-dlp") or "yt-dlp"
        elif platform.system() == "Linux":
            self.ffmpeg_exe = shutil.which("ffmpeg") or "ffmpeg"
            self.yt_dlp_exe = shutil.which("yt-dlp") or "yt-dlp"
        else:
            base_dir = os.path.dirname(os.path.abspath(__file__))
            self.ffmpeg_exe = os.path.join(base_dir, "ffmpeg", "ffmpeg.exe")
            self.yt_dlp_exe = os.path.join(base_dir, "yt-dlp", "yt-dlp.exe")

            if not os.path.isfile(self.ffmpeg_exe):
                self.ffmpeg_exe = shutil.which("ffmpeg") or "ffmpeg"
            if not os.path.isfile(self.yt_dlp_exe):
                self.yt_dlp_exe = shutil.which("yt-dlp") or None
        
        # If yt-dlp not found as executable, try python -m yt_dlp
        if not self.yt_dlp_exe or (not shutil.which(self.yt_dlp_exe) and not os.path.isfile(self.yt_dlp_exe)):
            try:
                result = subprocess.run(
                    [sys.executable, "-m", "yt_dlp", "--version"],
                    capture_output=True,
                    text=True,
                    timeout=5,
                    creationflags=subprocess.CREATE_NO_WINDOW if platform.system() == 'Windows' else 0
                )
                if result.returncode == 0:
                    self.yt_dlp_exe = [sys.executable, "-m", "yt_dlp"]
                    print("Using yt-dlp via python -m yt_dlp")
                else:
                    self.yt_dlp_exe = None
            except Exception:
                self.yt_dlp_exe = None
        
        # Verify yt-dlp is accessible
        if self.yt_dlp_exe:
            try:
                cmd = self.yt_dlp_exe if isinstance(self.yt_dlp_exe, list) else [self.yt_dlp_exe]
                result = subprocess.run(
                    cmd + ["--version"],
                    capture_output=True,
                    text=True,
                    timeout=5,
                    creationflags=subprocess.CREATE_NO_WINDOW if platform.system() == 'Windows' else 0
                )
                if result.returncode != 0:
                    print(f"Warning: yt-dlp may not be working correctly. Error: {result.stderr}")
            except Exception as e:
                print(f"Warning: Could not verify yt-dlp installation: {e}")
    
    def _yt_cmd(self, extra_args, search_spec):
        """Build yt-dlp command with proper executable and ffmpeg location.
        
        This is a centralized method to avoid code duplication.
        
        Args:
            extra_args: List of additional arguments for yt-dlp
            search_spec: The URL or search query to process
            
        Returns:
            List of command arguments ready for subprocess
        """
        # Unified search requests up to 20 results; keep the same bounded
        # search syntax here as search_youtube instead of treating it as a URL.
        bounded_search = re.fullmatch(r"ytsearch(?:[1-9]|1[0-9]|20):(.+)", search_spec)
        if bounded_search:
            search_query(bounded_search.group(1))
        else:
            search_spec = youtube_url(search_spec)
        if isinstance(self.yt_dlp_exe, list):
            cmd = self.yt_dlp_exe.copy()
        else:
            cmd = [self.yt_dlp_exe]
        cmd.append("--no-config")
        cmd.append("--force-ipv4")
        # yt-dlp enables Deno by default, but Node must be explicitly enabled.
        # Use the discovered absolute path, including on Windows with spaces.
        if not hasattr(self, "_js_runtime"):
            self._js_runtime = self._find_js_runtime()
        if self._js_runtime:
            cmd += ["--js-runtimes", self._js_runtime]
        # Only add ffmpeg-location if ffmpeg is in a specific directory
        ffmpeg_dir = os.path.dirname(self.ffmpeg_exe) if isinstance(self.ffmpeg_exe, str) and os.path.dirname(self.ffmpeg_exe) else ""
        if ffmpeg_dir and os.path.isdir(ffmpeg_dir):
            cmd.append(f"--ffmpeg-location={ffmpeg_dir}")
        cmd += ["--no-playlist", "--use-extractors", "youtube,youtube:tab,youtube:search"] + extra_args + ["--", search_spec]
        return cmd

    def _resolve_stream(self, base_args, search_spec, creationflags):
        """Use yt-dlp's current default clients without reading browser cookies."""
        cmd = self._yt_cmd(
            ["--socket-timeout", "10", "--retries", "1", "--extractor-retries", "1"] + base_args,
            search_spec,
        )
        try:
            ret = subprocess.run(cmd, capture_output=True, text=True,
                                 creationflags=creationflags, timeout=30)
        except subprocess.TimeoutExpired as exc:
            raise RuntimeError("YouTube stream resolution timed out after 30 seconds") from exc
        if ret.returncode == 0:
            return ret
        # Keep the original provider failure, rather than replacing it with an
        # unrelated browser-cookie/DPAPI error from a sequence of retries.
        error_detail = (ret.stderr or ret.stdout or "Unknown yt-dlp error").strip()
        raise RuntimeError(error_detail[-4096:])
    
    def _get_creationflags(self):
        """Get subprocess creation flags for the current platform."""
        return subprocess.CREATE_NO_WINDOW if platform.system() == 'Windows' else 0
    
    def normalize(self, text: str) -> str:
        """Lowercase and strip out any punctuation, leaving only word chars and spaces."""
        return re.sub(r"[^\w\s]", "", text.lower())
    
    def contains_keywords_in_order(self, candidate_title: str, keywords: list[str]) -> bool:
        txt = self.normalize(candidate_title)
        pos = 0
        for kw in keywords:
            idx = txt.find(kw, pos)
            if idx < 0:
                return False
            pos = idx + len(kw)
        return True
    
    def score_phase1_result(self, vid_title: str, uploader: str, duration: float, 
                           safe_title: str, safe_artist: str, spotify_sec: float = None,
                           duration_min: int = 0, duration_max: float = 600) -> int:
        """
        Score a Phase 1 result (0-100). Returns score >= 70 if result is acceptable.
        Higher score = better match.
        """
        score = 0
        vid_title_lower = vid_title.lower()
        safe_title_lower = safe_title.lower()
        uploader_lower = (uploader or '').lower()
        
        # Title matching (40 points max)
        if safe_title_lower in vid_title_lower:
            if vid_title_lower.startswith(safe_title_lower):
                score += 40
            else:
                score += 30
        else:
            # Partial title match
            title_words = safe_title_lower.split()
            matched_words = sum(1 for word in title_words if word in vid_title_lower)
            if matched_words > 0:
                score += (matched_words / len(title_words)) * 20
        
        # Artist matching (30 points max)
        if safe_artist and safe_artist.lower() != 'unknown':
            if safe_artist.lower() in uploader_lower:
                score += 30
            else:
                # Partial artist match
                artist_words = safe_artist.lower().split()
                matched_words = sum(1 for word in artist_words if word in uploader_lower)
                if matched_words > 0:
                    score += (matched_words / len(artist_words)) * 15
        
        # Duration matching (30 points max)
        if duration >= duration_min and duration <= duration_max:
            score += 20
            if spotify_sec:
                duration_diff = abs(duration - spotify_sec)
                if duration_diff <= 5:
                    score += 10  # Very close match
                elif duration_diff <= 10:
                    score += 5   # Close match
        else:
            # Out of range - no points
            pass
        
        return int(score)
    
    def search_youtube(self, query: str, duration_min: int = 0, duration_max: float = float("inf"), max_results: int = 3):
        """Search YouTube and return video information"""
        query = search_query(query)
        max_results = max(1, min(int(max_results), 20))
        creationflags = self._get_creationflags()
        
        # Check if yt-dlp is available
        if not self.yt_dlp_exe:
            raise Exception(f"yt-dlp not found. Please install it: pip install yt-dlp")
        
        # Always use deep search
        proc_q = subprocess.run(
            self._yt_cmd(["--flat-playlist", "--dump-single-json", "--no-playlist"], query if query.startswith("https://") else f"ytsearch{max_results}:{query}"),
            capture_output=True, text=True, creationflags=creationflags, timeout=30
        )
        if proc_q.returncode != 0:
            error_msg = proc_q.stderr or proc_q.stdout or "Unknown error"
            raise Exception(f"yt-dlp search failed: {error_msg[:500]}")
        try:
            data_q = json.loads(proc_q.stdout) or {}
        except json.JSONDecodeError as e:
            raise Exception(f"Failed to parse yt-dlp output: {e}. Output: {proc_q.stdout[:200]}")
        if not isinstance(data_q, dict):
            data_q = {}
        
        entries = data_q.get('entries') if isinstance(data_q.get('entries'), list) else ([data_q] if data_q.get('id') else [])
        results = []
        
        for entry in entries[:max_results]:
            if not isinstance(entry, dict):
                continue
            vid_id = entry.get('id')
            if not isinstance(vid_id, str) or not VIDEO_ID.fullmatch(vid_id):
                continue
            if entry.get('is_live') or entry.get('live_status') in ('is_live', 'is_upcoming', 'post_live'):
                continue
            # Flat YouTube results may omit metadata or explicitly return null.
            duration = entry.get('duration')
            if duration is None:
                duration = 0
            if (type(duration) not in (int, float) or not math.isfinite(duration)
                    or not duration_min <= duration <= duration_max):
                continue
            title = entry.get('title')
            uploader = entry.get('uploader') or entry.get('channel')
            
            results.append({
                'id': vid_id,
                'title': title if isinstance(title, str) and title else "YouTube video",
                'uploader': uploader if isinstance(uploader, str) else "",
                'duration': duration,
                'url': f"https://www.youtube.com/watch?v={vid_id}",
                'thumbnail': f"https://img.youtube.com/vi/{vid_id}/hqdefault.jpg"
            })
        
        return results
    
    def download_audio(self, url: str, title: str, artist: str = "", album: str = "",
                      output_format: str = "m4a", embed_thumbnail: bool = False, owner_id: int = None,
                      download_key: str = None, cancel_check=None,
                      timeout: float = 600, max_bytes: int = 536870912):
        """Publish only complete audio; a durable item key makes recovery idempotent."""
        url = youtube_url(url)
        if output_format not in ('m4a', 'mp3'):
            raise ValueError('Unsupported audio format')
        key = download_key or uuid.uuid4().hex
        if not re.fullmatch(r'[a-f0-9]{32}', key):
            raise ValueError('Invalid download identity')
        if cancel_check and cancel_check():
            raise DownloadCancelled('Download cancelled')
        output_folder = Path(self.output_dir)
        if owner_id is not None:
            output_folder /= 'users'
            output_folder /= str(int(owner_id))
        output_folder.mkdir(parents=True, exist_ok=True)
        name = re.sub(r'[^\w\s-]', '', f'{title} - {artist}' if artist else title).strip()[:160] or 'Unknown'
        destination = output_folder / f'{key}-{name}.{output_format}'
        # A recovered lease can briefly overlap the previous worker. Each
        # attempt must own its staging files, including cleanup, while the
        # durable key continues to identify only the completed destination.
        work = output_folder / f'.job-{key}-{uuid.uuid4().hex}'

        def result():
            return {'file_path': str(destination),
                    'filename': destination.relative_to(Path(self.output_dir)).as_posix(),
                    'title': title, 'artist': artist, 'album': album}

        # A crash after atomic publication but before recording job completion
        # must not download another copy of an already completed item.
        if download_key and destination.is_file() and destination.stat().st_size > 0:
            return result()
        work.mkdir(exist_ok=True)
        prefix = work / 'audio'
        candidate = work / f'audio.{output_format}'
        try:
            args = ['-f', 'bestaudio[ext=m4a]/bestaudio', '--output', str(prefix) + '.%(ext)s',
                    '--socket-timeout', '15', '--retries', '1', '--extractor-retries', '1',
                    '--max-filesize', str(max_bytes), '--no-playlist']
            if embed_thumbnail:
                args += ['--embed-thumbnail', '--add-metadata']
            args += (['--extract-audio', '--audio-format', 'mp3', '--audio-quality', '0']
                     if output_format == 'mp3' else ['--remux-video', 'm4a'])
            self._bounded_stream_process(args, url, str(prefix), max_bytes,
                                         timeout=timeout, cancel_check=cancel_check, label='Audio')
            if not candidate.is_file() or candidate.stat().st_size <= 0:
                raise RuntimeError('The download did not produce a complete audio file')
            if cancel_check and cancel_check():
                raise DownloadCancelled('Download cancelled')
            try:
                if output_format == 'm4a':
                    audio = MP4(str(candidate))
                    if not audio.tags:
                        audio.add_tags()
                    audio.tags['\xa9nam'] = title
                    if artist:
                        audio.tags['\xa9ART'] = artist
                    if album:
                        audio.tags['\xa9alb'] = album
                else:
                    audio = EasyID3(str(candidate))
                    audio['title'] = title
                    if artist:
                        audio['artist'] = artist
                    if album:
                        audio['album'] = album
                audio.save()
            except Exception:
                pass  # Failed tag enrichment must not discard valid audio.
            if cancel_check and cancel_check():
                raise DownloadCancelled('Download cancelled')
            # The child may exit between the last polling size check and its
            # final write; embedded tags can also increase the completed size.
            completed_bytes = candidate.stat().st_size
            if completed_bytes <= 0:
                raise RuntimeError('The download did not produce a complete audio file')
            if completed_bytes > max_bytes:
                raise RuntimeError('Audio download exceeds the file size limit')
            os.replace(candidate, destination)
            return result()
        finally:
            # This directory is created exclusively for this generated item ID.
            # Resolve before recursive cleanup so no link can escape its owner.
            if (work.exists() and not work.is_symlink() and
                    work.resolve().parent == output_folder.resolve()):
                shutil.rmtree(work)
    
    def get_streaming_url(self, url: str):
        """Reuse a validated CDN URL across a player's probes and byte ranges."""
        url = youtube_url(url)
        with self._stream_lock:
            cached = self._stream_urls.get(url)
            if cached and cached[0] > time.monotonic():
                return cached[1]
            self._stream_urls.pop(url, None)
            pending = self._pending_streams.get(url)
            if pending is None:
                self._pending_streams[url] = resolution = Future()

        # Concurrent probes share one extraction. Other tracks can resolve independently.
        if pending is not None:
            return pending.result()
        try:
            target = self._resolve_direct_url(url)
        except BaseException as exc:
            with self._stream_lock:
                del self._pending_streams[url]
            resolution.set_exception(exc)
            raise
        with self._stream_lock:
            del self._pending_streams[url]
            if len(self._stream_urls) >= self._STREAM_URL_LIMIT:
                self._stream_urls.pop(next(iter(self._stream_urls)))
            self._stream_urls[url] = (time.monotonic() + self._STREAM_URL_TTL, target)
        resolution.set_result(target)
        return target

    def _resolve_direct_url(self, url: str):
        creationflags = self._get_creationflags()
        
        # Check if yt-dlp is available
        if not self.yt_dlp_exe:
            raise Exception(f"yt-dlp not found. Please install it: pip install yt-dlp")
        
        # The proxy serves a single seekable byte stream; HLS/DASH manifests
        # cannot be handed to it as though their contents were audio bytes.
        base_args = [
            '-f', 'bestaudio[protocol=https][acodec^=mp4a]/bestaudio[protocol=https]/best[protocol=https][acodec!=none]',
            '-g'
        ]

        try:
            ret = self._resolve_stream(base_args, url, creationflags)
        except Exception as e:
            raise Exception(f"Failed to get streaming URL: {e}")
        
        try:
            streaming_url = streaming_target(ret.stdout.strip())
            path = urlsplit(streaming_url).path.lower()
            if "/manifest/" in path or path.endswith((".m3u8", ".mpd")):
                raise ValueError("A manifest cannot be proxied as audio")
        except ValueError as exc:
            raise RuntimeError("Invalid direct audio streaming URL received") from exc
        
        return streaming_url
    
    def download_for_streaming(self, url: str, output_path: str, max_bytes: int = 67108864):
        """Download audio in browser-compatible format for streaming"""
        url = youtube_url(url)
        creationflags = self._get_creationflags()
        
        # Check if yt-dlp is available
        if not self.yt_dlp_exe:
            raise Exception(f"yt-dlp not found. Please install it: pip install yt-dlp")
        
        # Keep a real extension template: conversion can change the source
        # container extension, so a literal '.tmp' filename is unreliable.
        temp_prefix = output_path + ".work"
        temp_output = temp_prefix + ".m4a"
        
        # Download as M4A (AAC) which is browser-compatible
        base_args = [
            '-f', 'bestaudio[ext=m4a]/bestaudio',
            '--extract-audio', '--audio-format', 'm4a', '--audio-quality', '192K',
            '--postprocessor-args', 'ffmpeg:-movflags +faststart',
            '--output', temp_prefix + '.%(ext)s',
            '--no-playlist',
            '--no-warnings',
            '--max-filesize', str(max_bytes),
        ]

        self._bounded_stream_process(base_args, url, temp_prefix, max_bytes)
        
        # Move temp file to final location
        if os.path.exists(temp_output):
            # On Windows, handle file replacement
            if os.path.exists(output_path):
                os.remove(output_path)
            os.rename(temp_output, output_path)
        else:
            raise Exception(f"Downloaded file not found: {temp_output}")
        
        if not os.path.exists(output_path):
            raise Exception(f"Downloaded file not found: {output_path}")
        
        return output_path

    def _bounded_stream_process(self, args, source, output_prefix, max_bytes, timeout=180,
                                cancel_check=None, label='Streaming'):
        """Bound all temporary container/remux bytes and the whole process tree."""
        command = self._yt_cmd(args, source)
        flags = self._get_creationflags()
        if platform.system() == 'Windows':
            flags |= subprocess.CREATE_NEW_PROCESS_GROUP
        prefix = Path(output_prefix)
        started = time.monotonic()
        process = None
        with tempfile.TemporaryFile() as log:
            try:
                if cancel_check and cancel_check():
                    raise DownloadCancelled('Download cancelled')
                process = subprocess.Popen(command, stdout=log, stderr=log, creationflags=flags,
                                           start_new_session=platform.system() != 'Windows')
                while True:
                    if cancel_check and cancel_check():
                        raise DownloadCancelled('Download cancelled')
                    if os.fstat(log.fileno()).st_size > 1048576:
                        raise RuntimeError(f'{label} download produced excessive diagnostic output')
                    size = 0
                    for path in prefix.parent.glob(prefix.name + '*'):
                        try:
                            if path.is_file():
                                size += path.stat().st_size
                        except FileNotFoundError:
                            pass  # ffmpeg atomically moved a file between checks.
                    if size > max_bytes:
                        raise RuntimeError(f"{label} download exceeds the file size limit")
                    if time.monotonic() - started > timeout:
                        raise RuntimeError(f"{label} download timed out")
                    if process.poll() is not None:
                        break
                    time.sleep(0.1)
                if process.returncode:
                    log.seek(0)
                    detail = log.read(4096).decode('utf-8', errors='replace')
                    raise RuntimeError("Failed to download audio: " + detail)
            finally:
                if process is not None and process.poll() is None:
                    try:
                        if platform.system() == 'Windows':
                            subprocess.run(['taskkill', '/PID', str(process.pid), '/T', '/F'],
                                           capture_output=True, creationflags=subprocess.CREATE_NO_WINDOW, timeout=10)
                        else:
                            os.killpg(process.pid, signal.SIGKILL)
                    except (OSError, subprocess.SubprocessError):
                        # The child may have exited between poll and tree-kill.
                        # Preserve the original cancellation/provider failure.
                        pass
                    try:
                        process.wait(timeout=10)
                    except subprocess.TimeoutExpired:
                        process.kill()
                        process.wait(timeout=10)
    
    def get_download_progress(self, url: str):
        """Get download progress for a URL"""
        return {"status": "downloading", "progress": 0}
    
    def convert_csv_to_m4a(self, csv_path: str, 
                           duration_min: int = 0, duration_max: float = 600,
                           exclude_instrumentals: bool = False, 
                           variants: list = None, progress_callback=None):
        """
        Convert CSV playlist to M4A files.
        Returns a dict with 'downloaded', 'not_found', and 'output_dir' keys.
        """
        if variants is None:
            variants = ['']
        
        creationflags = self._get_creationflags()
        
        # Check if yt-dlp is available
        if not self.yt_dlp_exe:
            raise Exception(f"yt-dlp not found. Please install it: pip install yt-dlp")
        
        playlist_name = os.path.splitext(os.path.basename(csv_path))[0]
        output_dir = os.path.join(self.output_dir, playlist_name)
        os.makedirs(output_dir, exist_ok=True)
        
        rows = list(csv.DictReader(open(csv_path, newline='', encoding='utf-8')))
        total = len(rows)
        archive_file = os.path.join(output_dir, 'downloaded.txt')
        downloaded = []
        not_found_songs = []
        start_time = time.time()
        
        for i, row in enumerate(rows, start=1):
            title = row.get('Track Name') or row.get('Track name') or 'Unknown'
            artist_raw = row.get('Artist Name(s)') or row.get('Artist name') or 'Unknown'
            artist_primary = re.split(r'[,/&]| feat\.| ft\.', artist_raw, flags=re.I)[0].strip()
            safe_artist = re.sub(r"[^\w\s]", '', artist_primary)
            album = row.get('Album Name') or row.get('Album') or playlist_name
            spotify_ms = row.get('Duration (ms)')
            spotify_sec = int(spotify_ms) / 1000 if spotify_ms and spotify_ms.isdigit() else None
            
            safe_title = re.sub(r"[^\w\s]", '', title)
            search_variants = variants.copy()
            if 'instrumental' in title.lower():
                search_variants.insert(0, 'instrumental')
            
            best_file = None
            for variant in search_variants:
                parts = [safe_title]
                if safe_artist and safe_artist.lower() != 'unknown':
                    parts.append(safe_artist)
                if variant:
                    parts.append(variant)
                q = ' '.join(parts)
                
                if progress_callback:
                    progress_callback(i, total, f"Searching: {q}")
                
                # Always use deep search
                proc_q = subprocess.run(
                    self._yt_cmd(["--flat-playlist", "--dump-single-json", "--no-playlist"], f"ytsearch1:{q}"),
                    capture_output=True, text=True, creationflags=creationflags, timeout=30
                )
                try:
                    data_q = json.loads(proc_q.stdout) or {}
                except Exception:
                    data_q = {}
                if not isinstance(data_q, dict):
                    data_q = {}
                entries_q = data_q.get('entries') if isinstance(data_q.get('entries'), list) else []
                top = entries_q[0] if entries_q else {}
                
                vid_title = top.get('title', '')
                upl = top.get('uploader', '')
                duration = top.get('duration', 0)
                
                # Score Phase 1 result (0-100, accept if >= 70)
                phase1_score = self.score_phase1_result(
                    vid_title, upl, duration, safe_title, safe_artist, 
                    spotify_sec, duration_min, duration_max
                )
                
                if phase1_score >= 70:
                    # Good enough match from Phase 1
                    download_spec = top.get('webpage_url', f"https://www.youtube.com/watch?v={top.get('id','')}")
                else:
                        # Phase 2: deep-search candidate IDs with parallel fetching
                        proc_ids = subprocess.run(
                            self._yt_cmd(["--flat-playlist", "--dump-single-json", "--no-playlist"], f"ytsearch3:{q}"),
                            capture_output=True, text=True, creationflags=creationflags, timeout=30
                        )
                        try:
                            tmp = json.loads(proc_ids.stdout) or {}
                        except Exception:
                            tmp = {}
                        data_ids = tmp if isinstance(tmp, dict) else {}
                        entries_ids = data_ids.get('entries') if isinstance(data_ids.get('entries'), list) else []
                        ids = [e for e in entries_ids if isinstance(e, dict)][:3]
                        
                        if not ids:
                            download_spec = f"ytsearch1:{q}"
                        else:
                            # Parallel metadata fetching
                            def fetch_metadata(vid_entry):
                                """Fetch full metadata for a video ID"""
                                vid = vid_entry.get('id')
                                if not vid:
                                    return None
                                url = f"https://www.youtube.com/watch?v={vid}"
                                proc_i = subprocess.run(
                                    self._yt_cmd(["--dump-single-json", "--no-playlist"], url),
                                    capture_output=True, text=True, creationflags=creationflags, timeout=30
                                )
                                if "Sign in to confirm your age" in (proc_i.stderr or ''):
                                    return None
                                try:
                                    return json.loads(proc_i.stdout) or {}
                                except Exception:
                                    return None
                            
                            scored = []
                            first_words = self.normalize(title).split()[:5]
                            found_excellent_match = False
                            excellent_url = None
                            
                            # Fetch all metadata in parallel
                            with ThreadPoolExecutor(max_workers=3) as executor:
                                future_to_entry = {executor.submit(fetch_metadata, entry): entry for entry in ids}
                                
                                for future in as_completed(future_to_entry):
                                    info = future.result()
                                    if not info:
                                        continue
                                    
                                    raw_title = info.get('title', '')
                                    low = raw_title.lower()
                                    up2 = (info.get('uploader') or '').lower()
                                    dur2 = info.get('duration') or 0
                                    
                                    # Basic filters
                                    if dur2 < duration_min or dur2 > duration_max:
                                        continue
                                    if 'shorts/' in info.get('webpage_url', '') or '#shorts' in low:
                                        continue
                                    if safe_artist.lower() and safe_artist.lower() not in up2:
                                        continue
                                    if variant and variant.lower() not in low:
                                        continue
                                    if not self.contains_keywords_in_order(raw_title, first_words):
                                        continue
                                    
                                    # Score the match
                                    score = 100 if low.startswith(safe_title.lower()) else 80
                                    if spotify_sec:
                                        score -= abs(dur2 - spotify_sec)
                                    
                                    url = info.get('webpage_url', f"https://www.youtube.com/watch?v={info.get('id', '')}")
                                    scored.append((score, url))
                                    
                                    # Early exit: if we found a very good match (>= 90), stop processing
                                    if score >= 90:
                                        excellent_url = url
                                        found_excellent_match = True
                                        for f in future_to_entry:
                                            f.cancel()
                                        break
                            
                            if found_excellent_match and excellent_url:
                                # Use the excellent match immediately
                                download_spec = excellent_url
                            elif scored:
                                # Use the best match from scored results
                                download_spec = max(scored, key=lambda x: x[0])[1]
                            else:
                                download_spec = f"ytsearch1:{q}"
                
                # Download
                file_title = re.sub(r"[^\w\s]", "", title).strip()
                base = f"{i:03d} - {file_title}" + (f" - {variant}" if variant else "")
                tmpl = base + ".%(ext)s"
                download_args = [
                    '--download-archive', archive_file,
                    '-f', 'bestaudio[ext=m4a]/bestaudio',
                    '--output', os.path.join(output_dir, tmpl),
                    '--no-playlist',
                    '--remux-video', 'm4a'
                ]
                
                if exclude_instrumentals:
                    download_args += ['--reject-title', 'instrumental']
                cmd_dl = self._yt_cmd(download_args, download_spec)
                
                ret = subprocess.run(cmd_dl, capture_output=True, text=True, creationflags=creationflags, timeout=300)
                if ret.returncode != 0:
                    stderr = ret.stderr or ''
                    if 'Sign in to confirm your age' in stderr:
                        not_found_songs.append({
                            'Track Name': title,
                            'Artist Name(s)': artist_primary,
                            'Album Name': album,
                            'Track Number': i,
                            'Error': 'Age-restricted video'
                        })
                        break
                    else:
                        continue
                
                candidate_path = os.path.join(output_dir, base + '.m4a')
                if os.path.isfile(candidate_path):
                    best_file = candidate_path
                    # Embed metadata
                    try:
                        audio = MP4(best_file)
                        tags = audio.tags or MP4Tags()
                        tags['\xa9nam'] = [title]
                        tags['\xa9ART'] = [artist_primary]
                        tags['\xa9alb'] = [album]
                        audio.save()
                    except Exception as e:
                        print(f"Warning: Could not embed metadata: {e}")
                    downloaded.append(os.path.basename(best_file))
                    break
            
            if not best_file:
                not_found_songs.append({
                    'Track Name': title,
                    'Artist Name(s)': artist_primary,
                    'Album Name': album,
                    'Track Number': i,
                    'Error': 'No valid download'
                })
            
            if progress_callback:
                elapsed = time.time() - start_time
                eta = timedelta(seconds=int((elapsed/i)*(total-i))) if i > 0 else timedelta(0)
                progress_callback(i, total, f"Downloaded {i}/{total}, ETA: {eta}")
        
        # Save not found songs to CSV
        if not_found_songs:
            nf_path = os.path.join(output_dir, f"{playlist_name}_not_found.csv")
            with open(nf_path, 'w', newline='', encoding='utf-8') as cf:
                writer = csv.DictWriter(cf, fieldnames=['Track Name', 'Artist Name(s)', 'Album Name', 'Track Number', 'Error'])
                writer.writeheader()
                writer.writerows(not_found_songs)
        
        return {
            'downloaded': downloaded,
            'not_found': not_found_songs,
            'output_dir': output_dir,
            'total': total,
            'success_count': len(downloaded)
        }

    def convert_csv_to_playlist(self, csv_path: str, 
                                duration_min: int = 0, duration_max: float = 600,
                                exclude_instrumentals: bool = False, 
                                variants: list = None, progress_callback=None):
        """
        Convert CSV playlist to playlist entries (search only, no download).
        Returns a dict with 'tracks', 'not_found', and 'total' keys.
        'tracks' contains list of dicts with 'title', 'artist', 'album', 'url', 'thumbnail', 'duration'.
        """
        if variants is None:
            variants = ['']
        
        creationflags = self._get_creationflags()
        
        # Check if yt-dlp is available
        if not self.yt_dlp_exe:
            raise Exception(f"yt-dlp not found. Please install it: pip install yt-dlp")
        
        playlist_name = os.path.splitext(os.path.basename(csv_path))[0]
        
        rows = list(csv.DictReader(open(csv_path, newline='', encoding='utf-8')))
        total = len(rows)
        tracks = []
        not_found_songs = []
        start_time = time.time()
        
        for i, row in enumerate(rows, start=1):
            title = row.get('Track Name') or row.get('Track name') or 'Unknown'
            artist_raw = row.get('Artist Name(s)') or row.get('Artist name') or 'Unknown'
            artist_primary = re.split(r'[,/&]| feat\.| ft\.', artist_raw, flags=re.I)[0].strip()
            safe_artist = re.sub(r"[^\w\s]", '', artist_primary)
            album = row.get('Album Name') or row.get('Album') or playlist_name
            spotify_ms = row.get('Duration (ms)')
            spotify_sec = int(spotify_ms) / 1000 if spotify_ms and spotify_ms.isdigit() else None
            
            safe_title = re.sub(r"[^\w\s]", '', title)
            search_variants = variants.copy()
            if 'instrumental' in title.lower():
                search_variants.insert(0, 'instrumental')
            
            best_track = None
            for variant in search_variants:
                parts = [safe_title]
                if safe_artist and safe_artist.lower() != 'unknown':
                    parts.append(safe_artist)
                if variant:
                    parts.append(variant)
                q = ' '.join(parts)
                
                if progress_callback:
                    progress_callback(i, total, f"Searching: {q}")
                
                # Always use deep search - Phase 1: quick flat-playlist probe with scoring
                proc_q = subprocess.run(
                    self._yt_cmd(["--flat-playlist", "--dump-single-json", "--no-playlist"], f"ytsearch1:{q}"),
                    capture_output=True, text=True, creationflags=creationflags, timeout=30
                )
                try:
                    data_q = json.loads(proc_q.stdout) or {}
                except Exception:
                    data_q = {}
                if not isinstance(data_q, dict):
                    data_q = {}
                entries_q = data_q.get('entries') if isinstance(data_q.get('entries'), list) else []
                top = entries_q[0] if entries_q else {}
                
                vid_title = top.get('title', '')
                upl = top.get('uploader', '')
                duration = top.get('duration') or 0
                
                # Score Phase 1 result (0-100, accept if >= 70)
                phase1_score = self.score_phase1_result(
                    vid_title, upl, duration, safe_title, safe_artist, 
                    spotify_sec, duration_min, duration_max
                )
                
                if phase1_score >= 70:
                    # Good enough match from Phase 1
                    vid_id = top.get('id', '')
                    if vid_id:
                        best_track = {
                            'title': title,
                            'artist': artist_primary,
                            'album': album,
                            'url': top.get('webpage_url', f"https://www.youtube.com/watch?v={vid_id}"),
                            'thumbnail': f"https://img.youtube.com/vi/{vid_id}/hqdefault.jpg",
                            'duration': duration
                        }
                        break
                else:
                        # Phase 2: deep-search candidate IDs with parallel fetching
                        proc_ids = subprocess.run(
                            self._yt_cmd(["--flat-playlist", "--dump-single-json", "--no-playlist"], f"ytsearch3:{q}"),
                            capture_output=True, text=True, creationflags=creationflags, timeout=30
                        )
                        try:
                            tmp = json.loads(proc_ids.stdout) or {}
                        except Exception:
                            tmp = {}
                        data_ids = tmp if isinstance(tmp, dict) else {}
                        entries_ids = data_ids.get('entries') if isinstance(data_ids.get('entries'), list) else []
                        ids = [e for e in entries_ids if isinstance(e, dict)][:3]
                        
                        if not ids:
                            # No candidates found, skip to next variant
                            continue
                        
                        # Parallel metadata fetching
                        def fetch_metadata(vid_entry):
                            """Fetch full metadata for a video ID"""
                            vid = vid_entry.get('id')
                            if not vid:
                                return None
                            url = f"https://www.youtube.com/watch?v={vid}"
                            proc_i = subprocess.run(
                                self._yt_cmd(["--dump-single-json", "--no-playlist"], url),
                                capture_output=True, text=True, creationflags=creationflags, timeout=30
                            )
                            if "Sign in to confirm your age" in (proc_i.stderr or ''):
                                return None
                            try:
                                return json.loads(proc_i.stdout) or {}
                            except Exception:
                                return None
                        
                        scored = []
                        first_words = self.normalize(title).split()[:5]
                        found_excellent_match = False
                        excellent_track = None
                        
                        # Fetch all metadata in parallel
                        with ThreadPoolExecutor(max_workers=3) as executor:
                            future_to_entry = {executor.submit(fetch_metadata, entry): entry for entry in ids}
                            
                            for future in as_completed(future_to_entry):
                                info = future.result()
                                if not info:
                                    continue
                                
                                raw_title = info.get('title', '')
                                low = raw_title.lower()
                                up2 = (info.get('uploader') or '').lower()
                                dur2 = info.get('duration') or 0
                                
                                # Basic filters
                                if dur2 < duration_min or dur2 > duration_max:
                                    continue
                                if 'shorts/' in info.get('webpage_url', '') or '#shorts' in low:
                                    continue
                                if safe_artist.lower() and safe_artist.lower() not in up2:
                                    continue
                                if variant and variant.lower() not in low:
                                    continue
                                if not self.contains_keywords_in_order(raw_title, first_words):
                                    continue
                                
                                # Score the match
                                score = 100 if low.startswith(safe_title.lower()) else 80
                                if spotify_sec:
                                    score -= abs(dur2 - spotify_sec)
                                
                                vid_id = info.get('id', '')
                                if vid_id:
                                    track_info = {
                                        'title': title,
                                        'artist': artist_primary,
                                        'album': album,
                                        'url': info.get('webpage_url', f"https://www.youtube.com/watch?v={vid_id}"),
                                        'thumbnail': f"https://img.youtube.com/vi/{vid_id}/hqdefault.jpg",
                                        'duration': dur2
                                    }
                                    scored.append((score, track_info))
                                    
                                    # Early exit: if we found a very good match (>= 90), stop processing
                                    if score >= 90:
                                        excellent_track = track_info
                                        found_excellent_match = True
                                        # Cancel remaining futures
                                        for f in future_to_entry:
                                            f.cancel()
                                        break
                        
                        if found_excellent_match and excellent_track:
                            # Use the excellent match immediately
                            best_track = excellent_track
                            break
                        elif scored:
                            # Use the best match from scored results
                            best_track = max(scored, key=lambda x: x[0])[1]
                            break
                
                if best_track:
                    break
            
            if best_track:
                tracks.append(best_track)
            else:
                not_found_songs.append({
                    'Track Name': title,
                    'Artist Name(s)': artist_primary,
                    'Album Name': album,
                    'Track Number': i,
                    'Error': 'No valid match found'
                })
            
            if progress_callback:
                elapsed = time.time() - start_time
                eta = timedelta(seconds=int((elapsed/i)*(total-i))) if i > 0 else timedelta(0)
                progress_callback(i, total, f"Searched {i}/{total}, ETA: {eta}")
        
        return {
            'tracks': tracks,
            'not_found': not_found_songs,
            'total': total,
            'success_count': len(tracks)
        }


