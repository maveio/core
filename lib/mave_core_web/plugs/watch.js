const player = document.querySelector('[data-watch-player]');
const { configureMave } = await import(player.dataset.configSrc);
configureMave(JSON.parse(player.dataset.config));
await import(player.dataset.componentSrc);
