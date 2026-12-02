// Pass checkouts of file-icons/atom and Octicons v4.4.0. Install Less so Node can
// resolve it from the Atom checkout. The output goes to stdout as AtomFileIcons.json.
import { readFile } from 'node:fs/promises';
import { createRequire } from 'node:module';
import { join, resolve } from 'node:path';

const [atomRoot, octiconsRoot] = process.argv.slice(2).map(path => resolve(path));
const require = createRequire(join(atomRoot, 'package.json'));
const less = require('less');
const [directories, files] = require('./lib/icons/.icondb.js');
const read = path => readFile(join(atomRoot, path), 'utf8');
const [icons, mixins, colours, octicons] = await Promise.all([
    read('styles/icons.less'),
    read('styles/mixins.less'),
    read('styles/colours.less'),
    readFile(join(octiconsRoot, 'build/font/octicons.css'), 'utf8'),
]);

const fontStyles = {
    fi: ['file-icons', 15],
    fa: ['fontawesome', 13],
    mf: ['mfixx', 14],
    devicons: ['devopicons', 16],
    octicons: ['octicons', 16],
};

const glyphs = new Map();
for (const [, name, properties] of icons.matchAll(/^\.([\w-]+):before\s*\{([^}\r\n]*)\}/gm)) {
    const content = properties.match(/content:\s*"([^"]+)"/)?.[1];
    if (!content) continue;
    const [, style] = properties.match(/^\s*\.(\w+);/);
    const [font, defaultSize] = fontStyles[style];
    const size = Number(properties.match(/font-size:\s*(\d+)px/)?.[1] ?? defaultSize);
    const codePoint = content.startsWith('\\') ? parseInt(content.slice(1), 16) : content.codePointAt(0);
    glyphs.set(name, { font, codePoint, size });
}
for (const [, name, code] of octicons.matchAll(/\.octicon-([\w-]+):before\s*\{\s*content:\s*"\\([\da-f]+)"/gi)) {
    glyphs.set(`icon-${name}`, { font: 'octicons', codePoint: parseInt(code, 16), size: 16 });
}

const paletteStyles = `.dark-grey:before { color: @dark-grey; }\n${mixins}\n${colours}`
    .replace(/^@import .*;$/gm, '');
async function palette(background) {
    const result = await less.render(`${paletteStyles}\n@tree-view-background-color: ${background};`);
    const entries = [...result.css.matchAll(/^\.([\w-]+):before\s*\{\s*color:\s*#([\da-f]{6});/gmi)];
    return new Map(entries.map(([, name, rgb]) => [name, parseInt(rgb, 16)]));
}
const [lightPalette, darkPalette] = await Promise.all([palette('#fff'), palette('#000')]);

function exportRule([icon, [dark, light], pattern]) {
    if (!glyphs.has(icon)) throw new Error(`Missing glyph for ${icon}`);
    return {
        icon,
        pattern: pattern.source,
        caseInsensitive: pattern.ignoreCase || undefined,
        light: lightPalette.get(light),
        dark: darkPalette.get(dark),
    };
}

const rules = {
    fileNames: files[0].map(exportRule),
    filePaths: files[1][2].map(index => exportRule(files[0][index])),
    directoryNames: directories[0].map(exportRule),
    directoryPaths: directories[1][2].map(index => exportRule(directories[0][index])),
};
const usedGlyphs = new Set([
    'default-icon', 'icon-file-directory', 'icon-file-symlink-directory', 'icon-file-symlink-file', 'icon-link',
    ...Object.values(rules).flat().map(rule => rule.icon),
]);
const glyphLines = [...usedGlyphs].sort().map(name => `    ${JSON.stringify(name)}: ${JSON.stringify(glyphs.get(name))}`);
const ruleLists = Object.entries(rules).map(([name, list]) => {
    const rows = list.map(rule => `    ${JSON.stringify(rule)}`);
    return `  "${name}": [\n${rows.join(',\n')}\n  ]`;
});
console.log(`{\n  "glyphs": {\n${glyphLines.join(',\n')}\n  },\n${ruleLists.join(',\n')}\n}`);
