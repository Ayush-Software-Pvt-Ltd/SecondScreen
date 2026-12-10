# SecondScreen website

The product page served at https://ayushsoftware.com/second-screen/.

Plain HTML, CSS and a little JavaScript. There is no build step and no analytics.

```
index.html          the whole page, including JSON-LD (SoftwareApplication, FAQPage, HowTo)
assets/site.css     all styles
assets/site.js      the setup tabs (every panel shows without JavaScript)
assets/img/         icons, the social share image, the APK QR code, screenshots
tools/              helpers that regenerate images (not deployed)
```

## Preview locally

```sh
cd website
python3 -m http.server 8765
# open http://127.0.0.1:8765/
```

## Deploy

The server caches CSS, JS and images for a year as `immutable`, so every `assets/` link in `index.html` carries a content hash (`assets/site.css?v=1a2b3c4d`). After changing anything in `assets/`, stamp the links again, then copy everything except `tools/` and this README into the `second-screen/` folder of the ayushsoftware.com web root:

```sh
python3 website/tools/stamp-assets.py
rsync -av --delete --exclude tools --exclude README.md website/ <server>:<webroot>/second-screen/
```

Every asset path is relative, so the page works from any folder. The canonical URL, `og:url` and `og:image` in `index.html` assume `https://ayushsoftware.com/second-screen/`. Update them if the page moves.

The main site sends every URL that is not a file to its PHP router, so `/second-screen/` would show the main site's "Page not found". The main `.htaccess` (in `public_html/`) needs these rules just before the `# --- Everything that is not a real file goes to the front controller ---` block, after the canonical-host and private-folder rules:

```apache
# Static sites in their own folder (for example /second-screen/) are served from
# their index.html instead of going through the PHP router.
RewriteCond %{THE_REQUEST} \s/+((?:[^/?\s]+/)+)index\.html[?\s]
RewriteRule ^ /%1 [R=301,L]
RewriteCond %{REQUEST_FILENAME} -d
RewriteCond %{REQUEST_FILENAME}/index.html -f
RewriteRule ^(.+[^/])$ /$1/ [R=301,L]
RewriteCond %{REQUEST_FILENAME} -d
RewriteCond %{REQUEST_FILENAME}/index.html -f
RewriteRule ^(.+/)$ $1index.html [L]
```

They redirect `/second-screen` and `/second-screen/index.html` to `/second-screen/` and serve its `index.html` there. Folders without an `index.html` and every other URL still go to the router.

Add the page to the main site's `sitemap.xml`:

```xml
<url>
  <loc>https://ayushsoftware.com/second-screen/</loc>
  <changefreq>monthly</changefreq>
  <priority>0.8</priority>
</url>
```

If ayushsoftware.com has no `robots.txt` yet, this one is enough:

```
User-agent: *
Allow: /
Sitemap: https://ayushsoftware.com/sitemap.xml
```

## Downloads

The download buttons link to stable GitHub Release asset names, so the page does not change for a new version:

- `https://github.com/Ayush-Software-Pvt-Ltd/SecondScreen/releases/latest/download/SecondScreen.dmg`
- `https://github.com/Ayush-Software-Pvt-Ltd/SecondScreen/releases/latest/download/SecondScreen.apk`

`scripts/publish-release.sh` uploads the assets under these names. The repository must be public for the links to work without signing in. After a release, update the version text in the download section ("Latest version ...") and `softwareVersion` in the JSON-LD.

## Regenerate images

- `tools/make-og.sh` renders `assets/img/og-image.png` (1200x630) from the hero drawing in `index.html`. Needs Google Chrome and `pngquant`, and stamps the asset links again.
- `tools/stamp-assets.py` updates the `?v=` hashes in `index.html`; `--check` fails when one is stale.
- `swift tools/make-qr.swift <url> assets/img/apk-qr.svg` renders the QR code for the APK download link.
