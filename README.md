# BeeLine Reader

BeeLine-style reading gradients for browsers and KOReader. Each line uses a colour ramp to help guide your eyes from the end of one line to the start of the next.

## Downloads

- [Download the Gradient Reader browser extension (ZIP)](https://github.com/sajin767/beeline/releases/download/v1.1/gradient-reader-extension.zip)
- [Download the BeeLine KOReader plugin (ZIP)](https://github.com/sajin767/beeline/releases/download/v1.1/beeline-koreader-plugin.zip)
- [View the v1.1 release](https://github.com/sajin767/beeline/releases/tag/v1.1)

## Example

Given two lines such as:

> The history of space exploration is a testament to human curiosity and ingenuity, and for centuries our ancestors\
> looked up at the stars and wondered what lay beyond our world.

The first line fades from black to red and the next from red to blue on a light page. Dark pages use a teal → amber → lavender sequence, while e-ink screens can use a greyscale fade.

![BeeLine gradient examples on light, dark, and greyscale e-ink pages](koreader-preview.png)

## Install the browser extension

1. Download and unzip `gradient-reader-extension.zip`.
2. Open `chrome://extensions` in Chrome and enable **Developer mode**.
3. Choose **Load unpacked** and select the extracted `gradient-reader` folder—the folder containing `manifest.json`.
4. Open a page containing paragraphs, then choose **Gradient Reader** from the browser toolbar and switch it **On**.

Live or busy regions, including streaming AI chat responses, are deliberately left unchanged so the extension cannot interrupt the page's text renderer.

## Install the KOReader plugin

1. Download and unzip `beeline-koreader-plugin.zip`.
2. Copy the extracted `beeline.koplugin` folder into KOReader's `plugins` directory. On a jailbroken Kindle, this is usually `/mnt/us/koreader/plugins/`.
3. Eject the device safely and fully restart KOReader.
4. Open a book, then go to **Typeset** (`Aa`) → **BeeLine reading gradient** → **Enable**.

See the [KOReader guide](koreader/README.md) for colour, strength, smoothness, and gesture settings.
