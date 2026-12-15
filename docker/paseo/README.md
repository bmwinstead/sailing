# Paseo pod image

This image runs the Paseo daemon and the agents. CI builds it from `Dockerfile`
when `docker/paseo/**` changes on `main`.

## Take a screenshot

Headless Chromium is in the image (Debian `chromium`). Run one command:

```sh
paseo-screenshot <url-or-file> <out.png> [width=1280] [height=800]
```

- The first argument is a URL (`http://localhost:3000`) or a path to a local HTML file.
- The tool writes a PNG to the second argument. It exits with 1 if no PNG is written.
- Start your dev server first and wait until it answers. The tool waits up to 5 seconds of page time.
- The tool shows the visible window only. It does not scroll. Make the height larger to see more of a long page.
- Use a size of 4000 pixels or less for each side. Larger sizes use a lot of memory.
- Read the PNG with your image reader to look at it.

## Use Chromium directly

The agents have no root and the pod has no user namespaces for them. Chromium
must start with these flags:

- `--headless` (no display).
- `--no-sandbox` (the sandbox cannot start without privileges).
- `--disable-dev-shm-usage` (the pod `/dev/shm` is only 64 MB, so Chromium uses `/tmp`).

Puppeteer reads `PUPPETEER_EXECUTABLE_PATH`, and the image sets it. Playwright
has no such variable. Give it the path and the flags:

```js
chromium.launch({
  executablePath: '/usr/bin/chromium',
  args: ['--no-sandbox', '--disable-dev-shm-usage'],
});
```

Do not run `playwright install`. It downloads a second copy of the browser.

## Not in the image

There is no CJK font. Chinese, Japanese and Korean text shows as empty boxes.
Add `fonts-noto-cjk` (about 60 MB) to the `Dockerfile` if a page needs it.
