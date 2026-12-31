// Builds platforms/windows/src/MySynologyPhotos.App/Assets/world.bin, the map of
// the Windows app, from Natural Earth (public domain). Needed only to refresh it.
//
// Usage: node scripts/windows/build-map-data.mjs <folder with the geojson files>
// Files: ne_50m_land, ne_50m_lakes, ne_50m_admin_0_boundary_lines_land and
// ne_50m_populated_places_simple (.geojson) from
// https://github.com/nvkelso/natural-earth-vector/tree/master/geojson
//
// Format, little endian: int32 count, then per shape: byte kind (0 land, 1 lake,
// 2 border), int32 points, points as uint16 x, y. Then int32 count, then per
// city: uint16 x, y, byte rank (0 is most important), byte length, UTF-8 name.
// Coordinates are Web Mercator, 0 to 65535 over the whole square world.
import fs from 'fs';
import path from 'path';
import { fileURLToPath } from 'url';

const folder = process.argv[2];
if (!folder) { console.error('usage: build-map-data.mjs <folder with the geojson files>'); process.exit(2); }
const read = name => JSON.parse(fs.readFileSync(path.join(folder, `${name}.geojson`), 'utf8')).features;
const round = v => Math.max(0, Math.min(65535, Math.round(v * 65535)));
const project = ([lon, lat]) => {
  const s = Math.sin(Math.max(-85.0511, Math.min(85.0511, lat)) * Math.PI / 180);
  return [round((lon + 180) / 360), round(0.5 - Math.log((1 + s) / (1 - s)) / (4 * Math.PI))];
};
const chunks = [];
const int32 = v => { const b = Buffer.alloc(4); b.writeInt32LE(v); chunks.push(b); };
const shapes = [];
const add = (kind, line, minimum) => {
  const points = line.map(project).filter((p, i, a) => i === 0 || p[0] !== a[i - 1][0] || p[1] !== a[i - 1][1]);
  if (points.length >= minimum) shapes.push([kind, points]);
};
const lines = g => g.type === 'Polygon' || g.type === 'MultiLineString' ? g.coordinates
  : g.type === 'MultiPolygon' ? g.coordinates.flat() : [g.coordinates];
for (const f of read('ne_50m_land')) for (const l of lines(f.geometry)) add(0, l, 3);
for (const f of read('ne_50m_lakes')) if ((f.properties.scalerank ?? 9) <= 3) add(1, lines(f.geometry)[0], 3);
for (const f of read('ne_50m_admin_0_boundary_lines_land')) for (const l of lines(f.geometry)) add(2, l, 2);
int32(shapes.length);
for (const [kind, points] of shapes) {
  chunks.push(Buffer.from([kind]));
  int32(points.length);
  chunks.push(Buffer.from(Uint16Array.from(points.flat()).buffer));
}
const cities = read('ne_50m_populated_places_simple');
int32(cities.length);
for (const { properties: p, geometry: g } of cities) {
  const name = Buffer.from(p.name, 'utf8').subarray(0, 255);
  chunks.push(Buffer.from(Uint16Array.from(project(g.coordinates)).buffer), Buffer.from([p.scalerank, name.length]), name);
}
const out = path.join(path.dirname(fileURLToPath(import.meta.url)), '../../platforms/windows/src/MySynologyPhotos.App/Assets/world.bin');
fs.writeFileSync(out, Buffer.concat(chunks));
console.log(`${shapes.length} shapes, ${shapes.reduce((n, s) => n + s[1].length, 0)} points, ${cities.length} cities, ${fs.statSync(out).size} bytes`);
