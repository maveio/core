import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import vm from 'node:vm'

const source = readFileSync(new URL('../../lib/mave_core/embeds/player_params.js', import.meta.url), 'utf8')

function loadPlayer(search) {
  const attributes = { embed: 'aaaaabbbbbccccc' }
  const style = { width: '100%' }
  const player = {
    setAttribute(name, value) { attributes[name] = value },
    style: { removeProperty(name) { delete style[name] } },
  }
  vm.runInNewContext(source, {
    document: { querySelector: () => player },
    location: { search },
    URL, URLSearchParams,
    CSS: { supports: (_, value) => value !== 'invalid' },
  })
  return { attributes, style }
}

test('decodes supported options without changing another iframe', () => {
  const query = '?color=ff6600&locale=de-AT&controls=play+time+seek&loop=false&muted&cache=true' +
    '&active-subtitle=nl&subtitles=nl%20en&aspect-ratio=16%2F9&width=80%25&height=auto' +
    '&autoplay=lazy&theme=dolphin&poster=12.5&opacity=80&quality=hd' +
    '&audiotracks=on&audioadjustments=off&type=wave&title=A%26B&subtitle=One%20two'
  const { attributes, style } = loadPlayer(query)
  assert.deepEqual(attributes, {
    embed: 'aaaaabbbbbccccc', color: '#ff6600', locale: 'de-AT', controls: 'play time seek',
    loop: 'false', muted: '', cache: 'true', 'active-subtitle': 'nl', subtitles: 'nl en',
    'aspect-ratio': '16/9', width: '80%', height: 'auto', autoplay: 'lazy', theme: 'dolphin',
    poster: '12.5', opacity: '80', quality: 'hd', audiotracks: 'on', audioadjustments: 'off',
    type: 'wave', title: 'A&B', subtitle: 'One two',
  })
  assert.deepEqual(style, {})
  assert.deepEqual(loadPlayer(''), { attributes: { embed: 'aaaaabbbbbccccc' }, style: { width: '100%' } })
})

test('ignores unknown keys, unsafe sources and invalid values', () => {
  const query = '?embed=another&token=ignore&onclick=alert(1)&style=display:none&src=x&__proto__=x' +
    '&theme=https://example.test/a.js&theme=../other&theme=data:text/javascript,x' +
    '&poster=javascript:alert(1)&poster=https://example.test/x),url(y' +
    '&controls=play+unknown&autoplay=never&loop=no&quality=4k&opacity=101' +
    '&locale=../other&active_subtitle=fr&audioadjustments=invalid&unknown=value' +
    '&color=invalid&width=invalid&aspect-ratio=invalid&height=invalid'
  assert.deepEqual(loadPlayer(query), loadPlayer(''))
})

test('preserves escaped colors and poster URLs and accepts the last valid value', () => {
  const { attributes } = loadPlayer('?color=red&color=%23123456&color=invalid&opacity=100' +
    '&poster=https%3A%2F%2Fexample.test%2Fposter.jpg%3Fx%3D1%26y%3D2')
  assert.equal(attributes.color, '#123456')
  assert.equal(attributes.opacity, 'ff')
  assert.equal(attributes.poster, 'https://example.test/poster.jpg?x=1&y=2')
})
