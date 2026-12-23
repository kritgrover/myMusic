"use strict";

const $ = selector => document.querySelector(selector);
const audio = $("audio");
const seek = $("#seek");
const storageKey = "myMusic.player.access";
let token = localStorage.getItem(storageKey);
let queue = [];
let index = -1;
let searchRequest;
let selection = 0;
let recent = [];
let liked = new Map();
const pendingLikes = new Set();
let libraryRevision = 0;
const queryInput = $("#query");
const account = $("#account");
$("#server").textContent = location.origin;

async function api(path, body, signal, method = body ? "POST" : "GET") {
  const headers = { "Content-Type": "application/json" };
  const session = token;
  if (session) headers.Authorization = "Bearer " + session;
  const response = await fetch(path, {
    method, headers, body: JSON.stringify(body), signal, cache: "no-store"
  });
  if (response.status === 401 && session && session === token) {
    signOut("Your session expired. Sign in again.");
  }
  if (!response.ok) throw new Error(String(response.status));
  return response.json();
}

function openPlayer(user) {
  $("#signin").hidden = true;
  $("#app").hidden = false;
  $("#account strong").textContent = $("#account span").textContent = user.username;
  $("#account b").textContent = user.username[0].toUpperCase();
  const hour = new Date().getHours();
  $("#greeting").textContent = hour < 12 ? "Good morning" : hour < 17 ? "Good afternoon" : "Good evening";
  showView("home");
  loadLikes();
  loadPlaylists();
}

function signOut(message = "") {
  token = null;
  localStorage.removeItem(storageKey);
  searchRequest?.abort();
  selection++;
  audio.pause();
  audio.removeAttribute("src");
  audio.load();
  if (navigator.mediaSession) navigator.mediaSession.metadata = null;
  // A fresh document drops account-specific views, playback URLs and handlers.
  if (message) sessionStorage.setItem("myMusic.signout", message);
  location.reload();
}

$("#login-error").textContent = sessionStorage.getItem("myMusic.signout") || "";
sessionStorage.removeItem("myMusic.signout");
document.addEventListener("click", event => {
  if (!account.contains(event.target)) account.open = false;
});
document.addEventListener("keydown", event => {
  if (event.key === "Escape") account.open = false;
  if (token && (event.ctrlKey || event.metaKey) && event.key.toLowerCase() === "k") {
    event.preventDefault();
    queryInput.focus();
  }
});

$("#signout").onclick = () => signOut();
$("#login").onsubmit = async event => {
  event.preventDefault();
  $("#login button").disabled = true;
  $("#login-error").textContent = "";
  try {
    const result = await api("/auth/login", {
      username: $("#username").value.trim(), password: $("#password").value
    });
    token = result.access_token;
    localStorage.setItem(storageKey, token);
    $("#login").reset();
    openPlayer(result.user);
  } catch (error) {
    $("#login-error").textContent = error.message === "401"
      ? "Check your username and password." : "Couldn’t sign in. Check the server and try again.";
  } finally {
    $("#login button").disabled = false;
  }
};

if (token) {
  $("#signin").hidden = true;
  api("/auth/me").then(openPlayer).catch(() => {
    if (token) {
      $("#signin").hidden = false;
      $("#login-error").textContent = "Couldn’t reach the server. Please try again.";
    }
  });
}

function clock(seconds) {
  seconds = Math.floor(seconds);
  const minutes = Math.floor(seconds / 60);
  const pad = value => String(value).padStart(2, "0");
  return (minutes >= 60 ? Math.floor(minutes / 60) + ":" + pad(minutes % 60) : minutes)
    + ":" + pad(seconds % 60);
}

function describe(element, track) {
  element.querySelector("strong").textContent = track.title;
  element.querySelector("small").textContent = track.uploader;
  const img = element.querySelector("img");
  img.hidden = !track.thumbnail;
  img.onerror = () => { img.hidden = true; };
  if (track.thumbnail) img.src = track.thumbnail;
}

// A source URL takes precedence over legacy playlist filename matches.
// Server files use their exact, owner-scoped path instead.
function trackSource(track) {
  return track.url || track.filename;
}

function mediaPath(track) {
  return track.url ? "/stream/" + encodeURIComponent(track.url)
    : "/downloads/" + track.filename.split("/").map(encodeURIComponent).join("/");
}

function authorize(track, signal) {
  return api("/media/authorize", { path: mediaPath(track) }, signal);
}

let playlistsLoaded = false;

function showPanel(name) {
  for (const tab of document.querySelectorAll("#tabs button")) {
    const active = tab.dataset.panel === name;
    tab.setAttribute("aria-pressed", String(active));
    $("#" + tab.dataset.panel).hidden = !active;
  }
  if (name === "playlists") {
    $("#playlist-detail").hidden = true;
    $("#playlists .shelf").hidden = false;
    if (!playlistsLoaded) loadPlaylists();
  } else if (name === "downloads") {
    loadDownloads();
  } else {
    loadLikes();
  }
  window.scrollTo(0, 0);
}

for (const tab of document.querySelectorAll("#tabs button")) {
  tab.onclick = () => showPanel(tab.dataset.panel);
}
$("#all-lists").onclick = () => showView("library");
$("#back").onclick = () => showPanel("playlists");

function playlistCard(list) {
  const button = $("#playlist-card").content.firstElementChild.cloneNode(true);
  const images = [...new Set(list.songs.map(song => song.thumbnail).filter(Boolean))];
  if (list.coverImage?.startsWith("https://")) images.splice(0, images.length, list.coverImage);
  for (const url of images.slice(0, images.length >= 4 ? 4 : 1)) {
    const image = new Image();
    image.alt = "";
    image.loading = "lazy";
    image.onerror = () => image.remove();
    image.src = url;
    button.querySelector(".collage").append(image);
  }
  button.querySelector("strong").textContent = list.name;
  button.querySelector("small").textContent = songCount(list.songs);
  button.onclick = () => openPlaylist(list);
  return button;
}

function songCount(songs) {
  return songs.length + (songs.length === 1 ? " song" : " songs");
}

async function loadPlaylists() {
  try {
    const lists = Object.values(await api("/playlists"));
    lists.sort((a, b) => b.updatedAt.localeCompare(a.updatedAt));
    $("#playlist-state").textContent = lists.length ? "" : "No playlists yet.";
    $("#made").hidden = !lists.length;
    $("#made .shelf").replaceChildren(...lists.slice(0, 8).map(playlistCard));
    $("#playlists .shelf").replaceChildren(...lists.map(playlistCard));
    playlistsLoaded = true;
  } catch {
    $("#playlist-state").textContent = "Couldn’t load playlists. Tap Playlists to retry.";
  }
}

function openPlaylist(list) {
  showView("library");
  $("#playlists .shelf").hidden = true;
  $("#playlist-detail").hidden = false;
  $("#playlist-detail h2").textContent = list.name;
  $("#playlist-detail small").textContent = songCount(list.songs);
  const songs = list.songs.filter(trackSource).map(song => ({ ...song, uploader: song.artist }));
  const filter = $("#filter");
  filter.value = "";
  filter.oninput = () => {
    const term = filter.value.trim().toLowerCase();
    const rows = term ? songs.filter(song =>
      [song.title, song.artist, song.album].some(text => text?.toLowerCase().includes(term))
    ) : songs;
    $("#playlist-detail p").textContent = rows.length ? "" : term ? "No matching songs." : "No playable songs.";
    $("#play-list").disabled = !rows.length;
    $("#play-list").onclick = () => select(rows, 0);
    renderTracks($("#playlist-detail .tracks"), rows);
  };
  filter.oninput();
}

let downloadsLoaded = false;
async function loadDownloads() {
  if (downloadsLoaded) return;
  const state = $("#downloads p");
  state.textContent = "Loading server files…";
  try {
    const { files } = await api("/downloads");
    const tracks = files.map(file => ({
      filename: file.filename, title: file.title || file.filename.split("/").pop(),
      uploader: file.artist || "Unknown artist", duration: 0
    }));
    state.textContent = tracks.length ? "" : "No files on this server.";
    renderTracks($("#downloads .tracks"), tracks);
    downloadsLoaded = true;
    // Embedded covers are private too. Keep credentials out of image URLs.
    const images = document.querySelectorAll("#downloads .cover img");
    tracks.forEach(async (track, i) => {
      try {
        const response = await fetch(mediaPath(track) + "/artwork", {
          headers: { Authorization: "Bearer " + token }
        });
        if (!response.ok) return;
        track.thumbnail = URL.createObjectURL(await response.blob());
        images[i].src = track.thumbnail;
        images[i].hidden = false;
      } catch { /* Keep the music note placeholder. */ }
    });
  } catch {
    state.textContent = "Couldn’t load downloads. Tap Server files to retry.";
  }
}

function showView(name) {
  for (const button of document.querySelectorAll("nav button")) {
    const active = button.dataset.view === name;
    button.setAttribute("aria-current", active ? "page" : "false");
    $("#" + button.dataset.view).hidden = !active;
  }
  if (name === "home") {
    $("#recent").hidden = !recent.length;
    renderTracks($("#recent .tracks"), recent);
  }
  if (name === "library") showPanel("playlists");
  window.scrollTo(0, 0);
}

for (const button of document.querySelectorAll("nav button")) {
  button.onclick = () => showView(button.dataset.view);
}
$("#find").onclick = () => queryInput.focus();
$("#open-library").onclick = () => showView("library");
$("#browse").onclick = () => {
  clearResults();
  showView("discover");
};
queryInput.onfocus = () => showView("discover");
if (window.visualViewport) {
  visualViewport.addEventListener("resize", () => {
    $("#app").classList.toggle("typing", visualViewport.height < innerHeight * .8);
  });
}

// Use the same genre order, palette and label hash as Flutter's BrowseCategoryCard.
const palette = ["#6366f1","#8b5cf6","#1d9e75","#d4537e","#378add","#ba7517","#d85a30","#534ab7","#0f6e56","#993556"];
const genres = ["Pop", "Rock", "Hip Hop", "Electronic", "Jazz", "Classical", "Indie", "Metal", "R&B",
  "Country", "K-Pop", "Latin", "Reggae", "Blues", "Soul", "Folk", "Punk", "Dance", "Lo-fi", "House"];
for (const grid of document.querySelectorAll(".genres")) {
  for (const genre of grid.closest("#home") ? genres.slice(0, 4) : genres) {
    const button = $("#genre").content.firstElementChild.cloneNode(true);
    const hash = [...genre].reduce((h, c) => (h * 31 + c.charCodeAt(0)) & 0x7fffffff, 0);
    button.style.setProperty("--color", palette[hash % palette.length]);
    button.querySelector("span").textContent = genre;
    button.onclick = () => {
      queryInput.value = genre + " music";
      $("#search").requestSubmit();
    };
    grid.append(button);
  }
}

function updateLikes() {
  for (const button of document.querySelectorAll(".like[data-key]")) {
    const key = button.dataset.key;
    const saved = liked.has(key);
    button.setAttribute("aria-pressed", String(saved));
    button.setAttribute("aria-label", saved ? "Remove from Liked Songs" : "Save to Liked Songs");
    button.disabled = pendingLikes.has(key);
  }
}

function bindLike(button, track) {
  button.hidden = !track.library_id;
  button.dataset.key = track.library_id;
  button.onclick = () => toggleLike(track);
}

function renderLibrary() {
  const songs = [...liked.values()].filter(trackSource);
  $("#library-state").textContent = songs.length ? "" : "Tap the heart on a YouTube song to save it here.";
  renderTracks($("#liked"), songs);

}

async function loadLikes() {
  if (pendingLikes.size) return;
  const revision = ++libraryRevision;
  try {
    const data = await api("/library");
    if (revision !== libraryRevision) return;
    liked = new Map(data.tracks.map(item => [item.id, {
      library_id: item.id, title: item.title, uploader: item.artist, duration: item.duration,
      id: item.source_id, url: item.url, filename: item.filename, thumbnail: item.thumbnail
    }]));
    renderLibrary();
  } catch {
    $("#library-state").textContent = "Couldn’t load your library. Open Library to retry.";
  }
}

async function toggleLike(track) {
  const key = track.library_id;
  if (pendingLikes.has(key)) return;
  libraryRevision++;
  pendingLikes.add(key);
  updateLikes();
  try {
    const path = "/library/tracks/" + encodeURIComponent(key);
    if (liked.has(key)) {
      await api(path, undefined, undefined, "DELETE");
      liked.delete(key);
    } else {
      // Only canonical track metadata belongs in the account library.
      const { id, title, uploader, url, duration, thumbnail } = track;
      await api(path, { source_id: id, title, artist: uploader, url, duration, thumbnail }, undefined, "PUT");
      liked = new Map([[key, track], ...liked]);
    }
    renderLibrary();
  } catch {
    $("#notice").textContent = "Couldn’t update Liked Songs. Tap the heart to retry.";
  } finally {
    pendingLikes.delete(key);
    updateLikes();
  }
}

function renderResults(tracks) {
  $("#status").classList.toggle("heading", tracks.length > 0);
  $("#status").textContent = tracks.length ? "Songs" : "No matches. Try another song or link.";
  renderTracks($("#results"), tracks);
}

function renderTracks(container, tracks) {
  container.replaceChildren();
  // Prepare just the first screen for a synchronous play gesture on iOS.
  if (!container.closest("[hidden]")) {
    for (const song of tracks.slice(0, 8)) {
      if (!song.media) authorize(song).then(media => { song.media = media; }).catch(() => {});
    }
  }
  tracks.forEach((track, i) => {
    const row = $("#row").content.firstElementChild.cloneNode(true);
    const play = row.querySelector(".track");
    play.dataset.video = trackSource(track);
    bindLike(row.querySelector(".like"), track);
    describe(row, track);
    row.querySelector(".length").textContent = track.duration ? clock(track.duration) : "";
    play.onclick = () => {
      if (queue[index] && trackSource(queue[index]) === trackSource(track)) toggle();
      else select(tracks, i);
    };
    container.append(row);
  });
  updateControls();
  updateLikes();
}

function clearResults() {
  queryInput.value = "";
  $("#clear").hidden = true;
  searchRequest?.abort();
  $("#results").replaceChildren();
  $("#status").textContent = "";
  $("#picks").hidden = false;
}

$("#clear").onclick = () => {
  clearResults();
  queryInput.focus();
};
queryInput.oninput = () => {
  $("#clear").hidden = !queryInput.value;
  if (!queryInput.value) clearResults();
};

$("#search").onsubmit = async event => {
  event.preventDefault();
  const query = $("#query").value.trim();
  if (!query) return;
  queryInput.blur();
  showView("discover");
  $("#clear").hidden = false;
  $("#status").classList.remove("heading");
  searchRequest?.abort();
  searchRequest = new AbortController();
  const { signal } = searchRequest;
  $("#results").replaceChildren();
  $("#picks").hidden = true;
  $("#status").textContent = "Searching…";
  try {
    const tracks = await api("/search", { query, max_results: 8, duration_max: 21600 }, signal);
    // Prepare only signed paths, never audio. Mobile browsers can then play on the tap itself.
    await Promise.all(tracks.map(async track => { track.media = await authorize(track, signal); }));
    if (!signal.aborted) renderResults(tracks);
  } catch (error) {
    if (!signal.aborted) $("#status").textContent = error.message === "400"
      ? "Enter a song, artist or single YouTube video link."
      : "Search failed. Check your connection and try again.";
  }
};

function updateControls() {
  const playing = !audio.error && !audio.paused && !audio.ended;
  $("#toggle").disabled = index < 0;
  $("#toggle").setAttribute("aria-label", playing ? "Pause" : "Play");
  $("#toggle use").setAttribute("href", playing ? "#pause" : "#play");
  $("#previous").disabled = index <= 0;
  $("#next").disabled = index + 1 >= queue.length;
  for (const row of document.querySelectorAll(".track")) {
    const current = row.dataset.video === (queue[index] && trackSource(queue[index]));
    row.setAttribute("aria-current", String(current));
    row.querySelector(".play use").setAttribute("href", current && playing ? "#pause" : "#play");
  }
}

function updateTime() {
  const duration = Number.isFinite(audio.duration) ? audio.duration : 0;
  seek.disabled = !duration;
  seek.max = duration || 1;
  seek.value = audio.currentTime;
  seek.style.setProperty("--position", (100 * seek.value / seek.max) + "%");
  seek.setAttribute("aria-valuetext", clock(audio.currentTime));
  $("#elapsed").textContent = clock(audio.currentTime);
  $("#total").textContent = clock(duration || queue[index]?.duration || 0);
}

function playbackError(error) {
  if (error?.name === "AbortError" || index < 0) return;
  $("#notice").textContent = error?.name === "NotAllowedError"
    ? "Tap play to start." : "Can’t play this track. Tap play to retry or choose another.";
  updateControls();
}

async function select(tracks, i) {
  const track = tracks[i];
  if (!track) return;
  const attempt = ++selection;
  queue = tracks;
  index = i;
  audio.pause();
  bindLike($("#player .like"), track);
  updateLikes();
  describe($("#player"), track);
  document.title = track.title + " · myMusic";
  $("#notice").textContent = "Loading audio…";
  $("#elapsed").textContent = "0:00";
  $("#total").textContent = clock(track.duration || 0);
  seek.value = 0;
  seek.style.setProperty("--position", "0%");
  seek.disabled = true;
  updateControls();
  try {
    if (!track.media || track.media.expires_at * 1000 <= Date.now() + 10000) {
      track.media = await authorize(track);
      if (attempt !== selection) return;
    }
    audio.src = track.media.url;
    await audio.play();
    if (attempt === selection && window.MediaMetadata && navigator.mediaSession) {
      navigator.mediaSession.metadata = new MediaMetadata({
        title: track.title, artist: track.uploader,
        artwork: track.thumbnail ? [{ src: track.thumbnail }] : []
      });
    }
  } catch (error) {
    if (attempt === selection) playbackError(error);
  }
}

function toggle() {
  if (audio.error || !queue[index]?.media) select(queue, index);
  else if (!audio.paused) audio.pause();
  else if (queue[index]?.media.expires_at * 1000 <= Date.now()) select(queue, index);
  else audio.play().catch(playbackError);
}

$("#toggle").onclick = toggle;
$("#previous").onclick = () => select(queue, index - 1);
$("#next").onclick = () => select(queue, index + 1);
seek.oninput = () => { audio.currentTime = Number(seek.value); };
audio.ontimeupdate = audio.ondurationchange = updateTime;
audio.onplay = updateControls;
audio.onpause = () => {
  if (!audio.error) $("#notice").textContent = "";
  updateControls();
};
audio.onplaying = () => {
  $("#notice").textContent = "";
  const current = queue[index];
  if (current) recent = [current, ...recent.filter(song => trackSource(song) !== trackSource(current))].slice(0, 6);
};
audio.onerror = () => playbackError();
audio.onended = () => select(queue, index + 1);
