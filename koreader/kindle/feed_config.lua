return {--do NOT change this line

 --HELP:
 -- use syntax: {"http://your-url.com", limit=max_number_of_items_to_be_created, download_full_article=true/false},

 -- remember to put coma at the end of each line!

 -- you can also edit this file in external text editor. Config file is located under:
 -- <your_download_directory>/feed_config.lua
 -- default: <koreader_dir>/news/feed_config.lua


 -- DETAILS:
 -- set 'limit' to "0" means no limit.

 -- 'download_full_article=true' - means download full article (may not always work correctly)
 -- 'download_full_article=false' - means use only feed description to create feeds. Sometimes this is only a summary or the first few lines, sometimes it's the full article.
 -- default value is 'false' (if no 'download_full_article' entry)

 -- 'include_images=true' - means download any images on the page and include them in the article
 -- 'include_images=false' - means ignore any images, only download the text (faster download, smaller file sizes)
 -- default value is 'false' (if no 'include_images' entry)

 -- 'enable_filter=true' - means filter using a CSS selector to delimit part of the page to just that and removes broken/annoying elements (does not apply if download_full_article=false)
 -- 'enable_filter=false' - means no such filtering and including the full page
 -- default value is 'false'

 -- 'filter_element="name_of_css.element.class" - means to filter the chosen CSS selector, it can be easily picked using a modern web browser
 -- The default value is empty. The default list of common selectors is used as fallback if this value is set.

 -- 'block_element="name_of_css.element.class" - means to remove the chosen CSS element, it can be easily picked using a modern web browser
 -- The default value is empty. The default list of common annoyances is used as fallback if this value is set.

 -- 'max_age = "7d"' - skip items older than this duration.
 --   Format: <integer><unit>. Units: s (second), m (minute), h (hour),
 --   d (day), w (week), M (month=30d), y (year=365d).
 --   M and y are fixed-length approximations (not calendar months/leap years).
 --   Examples: "30m", "12h", "7d", "1M".
 --   Feed must provide <pubDate> (RSS) or <updated>/<published> (Atom).
 --   If the feed lacks a date field, sync will error and ask you to remove
 --   this option.
 --   Default: not set (no age filter).

-- Optional 'credentials' element is used to authenticate on subscription based articles.
-- It is itself comprised of a 'url' strings, that is the url of the connexion form,
-- and an 'auth' table that contains form data used for user authentication {form_key = value, …}.
-- Exampple: credentials={url="https://secure.lemonde.fr/sfuser/connexion", auth={email="titi@gmouil.com", password="xxxx"}}

 -- comment out line ("--" at line start) to stop downloading source


 -- LIST YOUR FEEDS HERE:
 -- Tuned for learning options trading: Indian index and derivatives coverage.
 -- Every feed was checked and returns valid RSS. Downloading is text-only
 -- on purpose -- images make the epub much bigger and slow on a Paperwhite,
 -- and the BeeLine gradient only applies to text anyway.

 -- --- Derivatives and index news -------------------------------------------
 -- ET's options feed. Note the URL is the *stocks* feed id, which is what ET
 -- actually serves for /markets/options -- the page title says "Stocks-Markets",
 -- so this is the same stream as the stocks feed, not a separate one.
 { "https://economictimes.indiatimes.com/markets/options/rssfeeds/2146842.cms", limit = 6, download_full_article = true, include_images = false, enable_filter = true },

 -- The core markets stream: Nifty/Sensex moves, F&O, expiry coverage.
 { "https://economictimes.indiatimes.com/markets/stocks/rssfeeds/2146842.cms", limit = 8, download_full_article = true, include_images = false, enable_filter = true },

 -- Commodities -- crude and metals matter for index direction and options.
 { "https://economictimes.indiatimes.com/markets/commodities/rssfeeds/1808152121.cms", limit = 4, download_full_article = false, include_images = false, enable_filter = false },

 -- --- Broader Indian market reporting -------------------------------------
 { "https://www.moneycontrol.com/rss/marketreports.xml", limit = 6, download_full_article = true, include_images = false, enable_filter = true },
 { "https://feeds.feedburner.com/ndtvprofit-latest", limit = 6, download_full_article = true, include_images = false, enable_filter = true },
 { "https://www.thehindubusinessline.com/markets/feeder/default.rss", limit = 5, download_full_article = true, include_images = false, enable_filter = true },

 -- --- Learning, not news ---------------------------------------------------
 -- ET Wealth/Invest: personal finance and explainers, useful while learning.
 { "https://economictimes.indiatimes.com/wealth/invest/rssfeeds/837555174.cms", limit = 5, download_full_article = true, include_images = false, enable_filter = true },

}--do NOT change this line
