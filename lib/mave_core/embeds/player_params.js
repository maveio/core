const controls = new Set([
  'full', 'big', 'none', 'thumbnail', 'play', 'time', 'seek', 'volume',
  'audiotracks', 'audioadjustments', 'fullscreen', 'subtitles', 'rate',
  'airplay', 'cast', 'chromecast',
])

function validPoster(value) {
  if (value === 'custom' || /^\d+(?:\.\d+)?$/.test(value)) return true

  // Poster URLs are also used inside a CSS url() value.
  if (!/^https?:\/\//i.test(value) || /[\s"'()\\]/.test(value)) return false
  try {
    const url = new URL(value)
    return !url.username && !url.password
  } catch {
    return false
  }
}

function supported(name, value) {
  switch (name) {
    case 'loop':
    case 'muted':
    case 'cache':
      return ['', 'true', 'false'].includes(value)
    case 'autoplay':
      return ['always', 'lazy', 'true', 'false'].includes(value)
    case 'audiotracks':
    case 'audioadjustments':
      return ['auto', 'on', 'off'].includes(value)
    case 'quality':
      return ['sd', 'hd', 'fhd', 'qhd', 'uhd'].includes(value)
    case 'type':
      return value === 'line' || value === 'wave'
    case 'controls':
      return value.trim().split(/\s+/).every(key => controls.has(key))
    case 'theme':
      // Theme URLs import executable code. Only allow names resolved by the player.
      return /^[a-zA-Z0-9_-]+$/.test(value)
    case 'locale':
      return /^[a-z]+(?:-[a-z0-9]+)*$/i.test(value)
    case 'subtitles':
      return /^[a-zA-Z0-9_-]+(?:[\s,]+[a-zA-Z0-9_-]+)*$/.test(value)
    case 'active-subtitle':
      return /^[a-zA-Z0-9_-]+$/.test(value)
    case 'poster':
      return validPoster(value)
    case 'color':
      return /^[0-9a-f]{6}$/i.test(value) || CSS.supports('color', value)
    case 'opacity':
      return /^(?:[0-9a-f]{2}|\d|100)$/i.test(value)
    case 'width':
    case 'height':
    case 'aspect-ratio':
      return CSS.supports(name, value)
    case 'title':
    case 'subtitle':
      return true
    default:
      return false
  }
}

// Set attributes before the custom element upgrades and reads its manifest.
const player = document.querySelector('mave-player, mave-audio')
for (const [name, value] of new URLSearchParams(location.search)) {
  if (!supported(name, value)) continue
  if (name === 'width') player.style.removeProperty('width')
  if (name === 'color' && /^[0-9a-f]{6}$/i.test(value)) {
    player.setAttribute(name, '#' + value)
  } else if (name === 'opacity') {
    player.setAttribute(name, value === '100' ? 'ff' : value.padStart(2, '0'))
  } else {
    player.setAttribute(name, value)
  }
}
