import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import vm from 'node:vm'

const source = readFileSync(new URL('../js/app.js', import.meta.url), 'utf8')
const hookSource = source.slice(
  source.indexOf('const ThumbnailPreviewHook = {'),
  source.indexOf('const AutoOpenFilePickerHook = {'),
)
const hook = vm.runInNewContext(`${hookSource}; ThumbnailPreviewHook`, {
  URL,
  AbortController,
  document: { baseURI: 'https://dashboard.example/' },
  window: { addEventListener() {} },
})
const playlist = 'https://media.example/playlist.m3u8?token=example'
const original = 'https://media.example/original?signature=example'

test('signed playlists use the original when native HLS is unavailable', () => {
  for (const supported of [false, true]) {
    const context = { video: { canPlayType: () => supported ? 'maybe' : '' } }
    assert.equal(hook.selectPlayableSource.call(context, playlist, original), supported ? playlist : original)
    assert.equal(hook.selectPlayableSource.call(context, original, ''), original)
  }
})

test('tries the SD MP4 before native HLS and keeps the original after both fail', () => {
  let onError
  let loads = 0
  const context = {
    ...hook,
    el: { dataset: { previewSrc: playlist, fallbackSrc: original } },
    video: {
      canPlayType: () => 'maybe',
      addEventListener(event, handler) { if (event === 'error') onError = handler },
      getAttribute(name) { return this[name] },
      load() { loads++ },
    },
    scrubArea: { addEventListener() {} },
    videoContainer: {},
  }
  context.el.dataset.mp4Src = 'https://media.example/sd.mp4?signature=example'
  context.bindEvents()
  context.loadVideoSource()
  assert.equal(context.video.src, context.el.dataset.mp4Src)
  onError()
  assert.equal(context.video.src, playlist)
  onError()
  assert.equal(context.video.src, original)
  context.loadVideoSource()
  onError()
  assert.equal(loads, 3)
})

test('selecting a frame before video metadata loads uses the known duration', () => {
  let chosen
  const context = {
    ...hook,
    video: { duration: NaN },
    el: { dataset: { duration: '80' } },
    scrubArea: { getBoundingClientRect: () => ({ left: 0, width: 110 }) },
    videoContainer: {},
    handleWidth: () => 10,
    positionHandle() {},
    writeInputs(seconds) { chosen = seconds },
  }
  context.seekToPointer({ clientX: 55 })
  assert.equal(chosen, 40)
})

test('restores a removed video source without reloading a healthy preview', () => {
  let loads = 0
  const context = {
    ...hook,
    el: { dataset: { previewSrc: original } },
    video: {
      getAttribute(name) { return this[name] },
      load() { loads++ },
    },
  }
  context.loadVideoSource()
  context.loadVideoSource()
  assert.equal(loads, 1)
  delete context.video.src
  context.loadVideoSource()
  assert.equal(context.video.src, original)
  assert.equal(loads, 2)
})

test('metadata applies the latest input and the player previews only decoded draft frames', () => {
  const handlers = {}
  const frames = []
  const context = {
    ...hook,
    video: {
      duration: NaN, currentTime: 0, readyState: 0, videoWidth: 1920, videoHeight: 1080,
      addEventListener(event, handler) { handlers[event] = handler },
    },
    frame: { hidden: true, getContext: () => ({ drawImage: (...args) => frames.push(args) }) },
    player: { paused: true },
    canvas: {
      hidden: true, dataset: { publishedTime: '2' },
      getContext: () => ({ drawImage: (...args) => frames.push(args) }),
    },
    scrubArea: { addEventListener() {} },
    videoContainer: {},
    secondInput: { value: '2', addEventListener() {} },
    positionHandle() {},
  }
  context.bindEvents()
  context.syncFromInputs()
  context.secondInput.value = '5'
  context.video.duration = 10
  handlers.loadedmetadata()
  assert.equal(context.video.currentTime, 5)
  assert.equal(frames.length, 0)
  context.video.readyState = 4
  handlers.seeked()
  assert.deepEqual(frames, [[context.video, 0, 0, 320, 180], [context.video, 0, 0, 1280, 720]])
  context.video.seeking = true
  handlers.loadeddata()
  assert.equal(context.frame.hidden, false)
  assert.equal(frames.length, 2)
  context.video.seeking = false
  assert.equal(context.canvas.hidden, false)
  context.player.paused = false
  handlers.seeked()
  assert.equal(context.canvas.hidden, true)
  context.player.paused = true
  context.canvas.dataset.publishedTime = '5'
  handlers.seeked()
  assert.equal(frames.length, 4)
  assert.equal(context.canvas.hidden, true)
})
