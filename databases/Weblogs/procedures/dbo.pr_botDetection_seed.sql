-- ================================================================================================
-- Weblogs.dbo.pr_botDetection_seed
--
-- Adds and updates SQLBeat's built-in bot detection data: the published IP lists
-- (dm_ipListSource), the user agent rules (dm_userAgentRule), known network types
-- (dm_asnType, dm_asnKeyword), the private address ranges, and the bot detection settings.
-- Safe to run any time; the installer runs it, and so does the first step of the
-- "Monitor - Weblogs - Bot Detection" job, so improvements arrive with SQLBeat updates.
--
-- Only rows with isSeed = 1 are updated, and their isEnabled is left alone. To change a
-- built-in rule or list and keep your change, set its isSeed to 0. Your own rows (isSeed = 0)
-- are never touched. Settings are only added when missing.
--
-- exec pr_botDetection_seed
-- ================================================================================================
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE procedure [dbo].[pr_botDetection_seed]
as
begin
	set nocount on

	-- ********************************************************************************************
	-- Published IP lists. matchOrder: private 1, allow 2, verified bots 10, privacy relays 20,
	-- datacenters 30. Verified bots come before datacenters because many crawl from the clouds.
	-- ********************************************************************************************
	declare @tSources table (listName varchar(100), category varchar(30), listFamily varchar(50), url varchar(1000),
		format varchar(20), listFilter varchar(100), matchOrder int, refreshHours int)

	insert into @tSources values
		('Private and reserved', 'private', NULL, NULL, 'manual', NULL, 1, 0),
		('Allow list', 'allow', NULL, NULL, 'manual', NULL, 2, 0),
		('Google - common crawlers', 'search', 'Google', 'https://developers.google.com/static/crawling/ipranges/common-crawlers.json', 'cidr', NULL, 10, 24),
		('Google - special crawlers', 'search', 'Google', 'https://developers.google.com/static/crawling/ipranges/special-crawlers.json', 'cidr', NULL, 10, 24),
		('Google - user-triggered fetchers (Google)', 'fetcher', 'Google', 'https://developers.google.com/static/crawling/ipranges/user-triggered-fetchers-google.json', 'cidr', NULL, 10, 24),
		('Google - user-triggered agents', 'fetcher', 'Google', 'https://developers.google.com/static/crawling/ipranges/user-triggered-agents.json', 'cidr', NULL, 10, 24),
		('Bing', 'search', 'Bing', 'https://www.bing.com/toolbox/bingbot.json', 'cidr', NULL, 10, 24),
		('Apple - Applebot', 'search', 'Apple', 'https://search.developer.apple.com/applebot.json', 'cidr', NULL, 10, 24),
		('DuckDuckGo - DuckDuckBot', 'search', 'DuckDuckGo', 'https://duckduckgo.com/duckduckbot.json', 'cidr', NULL, 10, 24),
		('DuckDuckGo - DuckAssistBot', 'ai', 'DuckDuckGo', 'https://duckduckgo.com/duckassistbot.json', 'cidr', NULL, 10, 24),
		('OpenAI - GPTBot', 'ai', 'OpenAI', 'https://openai.com/gptbot.json', 'cidr', NULL, 10, 24),
		('OpenAI - OAI-SearchBot', 'ai', 'OpenAI', 'https://openai.com/searchbot.json', 'cidr', NULL, 10, 24),
		('OpenAI - ChatGPT-User', 'ai', 'OpenAI', 'https://openai.com/chatgpt-user.json', 'cidr', NULL, 10, 24),
		('Anthropic - Claude crawlers', 'ai', 'Anthropic', 'https://claude.com/crawling/bots.json', 'cidr', NULL, 10, 24),
		('Perplexity - PerplexityBot', 'ai', 'Perplexity', 'https://www.perplexity.com/perplexitybot.json', 'cidr', NULL, 10, 24),
		('Perplexity - Perplexity-User', 'ai', 'Perplexity', 'https://www.perplexity.com/perplexity-user.json', 'cidr', NULL, 10, 24),
		('Common Crawl - CCBot', 'ai', 'CommonCrawl', 'https://index.commoncrawl.org/ccbot.json', 'cidr', NULL, 10, 24),
		('HetrixTools - uptime monitors', 'monitoring', 'Hetrix', 'https://hetrixtools.com/resources/uptime-monitor-only-ips.txt', 'cidr', NULL, 10, 24),
		('Apple - iCloud Private Relay', 'privacy-relay', 'Apple Private Relay', 'https://mask-api.icloud.com/egress-ip-ranges.csv', 'cidr', NULL, 20, 168),
		('Amazon Web Services', 'datacenter', 'AWS', 'https://ip-ranges.amazonaws.com/ip-ranges.json', 'cidr', NULL, 30, 24),
		('Google Cloud', 'datacenter', 'Google Cloud', 'https://www.gstatic.com/ipranges/cloud.json', 'cidr', NULL, 30, 24),
		('Google - user-triggered fetchers (customers)', 'datacenter', 'Google Cloud', 'https://developers.google.com/static/crawling/ipranges/user-triggered-fetchers.json', 'cidr', NULL, 30, 24),
		('Microsoft Azure', 'datacenter', 'Azure', 'https://www.microsoft.com/en-us/download/details.aspx?id=56519', 'azure', 'AzureCloud', 30, 168),
		('Oracle Cloud', 'datacenter', 'Oracle', 'https://docs.oracle.com/en-us/iaas/tools/public_ip_ranges.json', 'cidr', NULL, 30, 24),
		('DigitalOcean', 'datacenter', 'DigitalOcean', 'https://digitalocean.com/geo/google.csv', 'cidr', NULL, 30, 24),
		('Linode (Akamai)', 'datacenter', 'Linode', 'https://geoip.linode.com/', 'cidr', NULL, 30, 24),
		('IPtoASN', 'asn', NULL, 'https://iptoasn.com/data/ip2asn-combined.tsv.gz', 'iptoasn', NULL, 99, 168)

	update s
		set category = t.category, listFamily = t.listFamily, url = t.url, format = t.format,
			listFilter = t.listFilter, matchOrder = t.matchOrder, refreshHours = t.refreshHours
		from dm_ipListSource s
		join @tSources t on t.listName = s.listName
		where s.isSeed = 1

	insert into dm_ipListSource (listName, category, listFamily, url, format, listFilter, matchOrder, refreshHours, isSeed)
	select t.listName, t.category, t.listFamily, t.url, t.format, t.listFilter, t.matchOrder, t.refreshHours, 1
		from @tSources t
		where not exists (select 1 from dm_ipListSource s (nolock) where s.listName = t.listName)

	-- private and reserved ranges: never blocked, never a bot
	declare @tPrivate table (cidr varchar(60))
	insert into @tPrivate values ('0.0.0.0/8'), ('10.0.0.0/8'), ('100.64.0.0/10'), ('127.0.0.0/8'), ('169.254.0.0/16'),
		('172.16.0.0/12'), ('192.168.0.0/16'), ('::1/128'), ('fc00::/7'), ('fe80::/10')

	declare @cCidr varchar(60) = ''
	while exists (select 1 from @tPrivate where cidr > @cCidr)
	begin
		select top 1 @cCidr = cidr from @tPrivate where cidr > @cCidr order by cidr
		exec pr_ipList_addManual 'Private and reserved', @cCidr, 'private'
	end

	-- ********************************************************************************************
	-- User agent rules. The highest priority match names the bot:
	--   100 bots whose addresses can be verified (claimsFamily)
	--    90 vulnerability scanners (malicious)
	--    80 other named bots, tools and libraries
	--    10 generic words (the original fn_isHuman list)
	--     5 the original "malicious" words: these mark a bot malicious unless it claims a
	--       verifiable operator or an allow rule matches
	-- ********************************************************************************************
	declare @tRules table (pattern varchar(400), ruleAction varchar(20), category varchar(30), botName varchar(100),
		claimsFamily varchar(50), priority int, notes varchar(500))

	insert into @tRules values
		-- verifiable: checked against the operator's published addresses
		('%Googlebot%', 'bot', 'search', 'Googlebot', 'Google', 100, NULL),
		('%AdsBot-Google%', 'bot', 'search', 'AdsBot-Google', 'Google', 100, NULL),
		('%Mediapartners-Google%', 'bot', 'search', 'Google AdSense', 'Google', 100, NULL),
		('%Google-InspectionTool%', 'bot', 'search', 'Google Inspection Tool', 'Google', 100, NULL),
		('%GoogleOther%', 'bot', 'search', 'GoogleOther', 'Google', 100, NULL),
		('%Storebot-Google%', 'bot', 'search', 'Storebot-Google', 'Google', 100, NULL),
		('%APIs-Google%', 'bot', 'search', 'APIs-Google', 'Google', 100, NULL),
		('%Google-Safety%', 'bot', 'search', 'Google-Safety', 'Google', 100, NULL),
		('%Google-Adwords%', 'bot', 'search', 'Google Ads', 'Google', 100, NULL),
		('%FeedFetcher-Google%', 'bot', 'fetcher', 'Google Feedfetcher', 'Google', 100, NULL),
		('%Google-Read-Aloud%', 'bot', 'fetcher', 'Google Read Aloud', 'Google', 100, NULL),
		('%Google-Site-Verification%', 'bot', 'fetcher', 'Google Site Verification', 'Google', 100, NULL),
		('%Google-CloudVertexBot%', 'bot', 'ai', 'Google-CloudVertexBot', 'Google', 100, NULL),
		('%bingbot%', 'bot', 'search', 'Bingbot', 'Bing', 100, NULL),
		('%adidxbot%', 'bot', 'search', 'Bing AdIdxBot', 'Bing', 100, NULL),
		('%BingPreview%', 'bot', 'search', 'BingPreview', 'Bing', 100, NULL),
		('%Applebot%', 'bot', 'search', 'Applebot', 'Apple', 100, NULL),
		('%DuckDuckBot%', 'bot', 'search', 'DuckDuckBot', 'DuckDuckGo', 100, NULL),
		('%DuckAssistBot%', 'bot', 'ai', 'DuckAssistBot', 'DuckDuckGo', 100, NULL),
		('%GPTBot%', 'bot', 'ai', 'GPTBot', 'OpenAI', 100, NULL),
		('%OAI-SearchBot%', 'bot', 'ai', 'OAI-SearchBot', 'OpenAI', 100, NULL),
		('%ChatGPT-User%', 'bot', 'ai', 'ChatGPT-User', 'OpenAI', 100, NULL),
		('%ClaudeBot%', 'bot', 'ai', 'ClaudeBot', 'Anthropic', 100, NULL),
		('%Claude-User%', 'bot', 'ai', 'Claude-User', 'Anthropic', 100, NULL),
		('%Claude-SearchBot%', 'bot', 'ai', 'Claude-SearchBot', 'Anthropic', 100, NULL),
		('%anthropic-ai%', 'bot', 'ai', 'anthropic-ai', 'Anthropic', 100, NULL),
		('%PerplexityBot%', 'bot', 'ai', 'PerplexityBot', 'Perplexity', 100, NULL),
		('%Perplexity-User%', 'bot', 'ai', 'Perplexity-User', 'Perplexity', 100, NULL),
		('%CCBot%', 'bot', 'ai', 'CCBot', 'CommonCrawl', 100, NULL),
		('%hetrix%', 'bot', 'monitoring', 'HetrixTools', 'Hetrix', 100, NULL),
		-- vulnerability scanners
		('%sqlmap%', 'malicious', 'scanner', 'sqlmap', NULL, 90, NULL),
		('%Nikto%', 'malicious', 'scanner', 'Nikto', NULL, 90, NULL),
		('%Nmap%', 'malicious', 'scanner', 'Nmap', NULL, 90, NULL),
		('%masscan%', 'malicious', 'scanner', 'masscan', NULL, 90, NULL),
		('%zgrab%', 'malicious', 'scanner', 'ZGrab', NULL, 90, NULL),
		('%Nuclei%', 'malicious', 'scanner', 'Nuclei', NULL, 90, NULL),
		('%WPScan%', 'malicious', 'scanner', 'WPScan', NULL, 90, NULL),
		('%Acunetix%', 'malicious', 'scanner', 'Acunetix', NULL, 90, NULL),
		('%Netsparker%', 'malicious', 'scanner', 'Netsparker', NULL, 90, NULL),
		('%DirBuster%', 'malicious', 'scanner', 'DirBuster', NULL, 90, NULL),
		('%gobuster%', 'malicious', 'scanner', 'gobuster', NULL, 90, NULL),
		('%Fuzz+Faster%', 'malicious', 'scanner', 'ffuf', NULL, 90, NULL),
		('%wfuzz%', 'malicious', 'scanner', 'wfuzz', NULL, 90, NULL),
		('%Hydra%', 'malicious', 'scanner', 'Hydra', NULL, 90, NULL),
		('%OpenVAS%', 'malicious', 'scanner', 'OpenVAS', NULL, 90, NULL),
		('%Nessus%', 'malicious', 'scanner', 'Nessus', NULL, 90, NULL),
		('%ZmEu%', 'malicious', 'scanner', 'ZmEu', NULL, 90, NULL),
		('%Morfeus%', 'malicious', 'scanner', 'Morfeus', NULL, 90, NULL),
		('%muieblackcat%', 'malicious', 'scanner', 'muieblackcat', NULL, 90, NULL),
		('%Jorgee%', 'malicious', 'scanner', 'Jorgee', NULL, 90, NULL),
		('%l9explore%', 'malicious', 'scanner', 'LeakIX', NULL, 90, NULL),
		('%l9tcpid%', 'malicious', 'scanner', 'LeakIX', NULL, 90, NULL),
		('%Burp%', 'malicious', 'scanner', 'Burp Suite', NULL, 90, NULL),
		('%WhatWeb%', 'malicious', 'scanner', 'WhatWeb', NULL, 90, NULL),
		('%Arachni%', 'malicious', 'scanner', 'Arachni', NULL, 90, NULL),
		('%w3af%', 'malicious', 'scanner', 'w3af', NULL, 90, NULL),
		('%Wapiti%', 'malicious', 'scanner', 'Wapiti', NULL, 90, NULL),
		('%skipfish%', 'malicious', 'scanner', 'skipfish', NULL, 90, NULL),
		('%feroxbuster%', 'malicious', 'scanner', 'feroxbuster', NULL, 90, NULL),
		('%Havij%', 'malicious', 'scanner', 'Havij', NULL, 90, 'SQL injection tool'),
		('%sqlninja%', 'malicious', 'scanner', 'sqlninja', NULL, 90, 'SQL injection tool'),
		('%commix%', 'malicious', 'scanner', 'Commix', NULL, 90, 'Command injection tool'),
		('%XSStrike%', 'malicious', 'scanner', 'XSStrike', NULL, 90, 'Cross-site scripting tool'),
		('%Jaeles%', 'malicious', 'scanner', 'Jaeles', NULL, 90, NULL),
		('Hello,[+ ]World%', 'malicious', 'scanner', 'Botnet probe', NULL, 90, 'IoT botnets probing with a placeholder user agent'),
		('Hello[+ ]World%', 'malicious', 'scanner', 'Botnet probe', NULL, 90, 'IoT botnets probing with a placeholder user agent'),
		-- internet research scanners: bots, not malicious by name alone
		('%CensysInspect%', 'bot', 'scanner', 'Censys', NULL, 80, NULL),
		('%Expanse%', 'bot', 'scanner', 'Palo Alto Expanse', NULL, 80, NULL),
		('%InternetMeasurement%', 'bot', 'scanner', 'Internet Measurement', NULL, 80, NULL),
		('%ModatScanner%', 'bot', 'scanner', 'Modat', NULL, 80, NULL),
		-- other search engines
		('%YandexBot%', 'bot', 'search', 'YandexBot', NULL, 80, NULL),
		('%YandexImages%', 'bot', 'search', 'YandexImages', NULL, 80, NULL),
		('%Baiduspider%', 'bot', 'search', 'Baiduspider', NULL, 80, NULL),
		('%Sogou%spider%', 'bot', 'search', 'Sogou', NULL, 80, NULL),
		('%SeznamBot%', 'bot', 'search', 'SeznamBot', NULL, 80, NULL),
		('%PetalBot%', 'bot', 'search', 'PetalBot', NULL, 80, NULL),
		('%Yeti/%', 'bot', 'search', 'Naver Yeti', NULL, 80, NULL),
		('%Exabot%', 'bot', 'search', 'Exabot', NULL, 80, NULL),
		('%MojeekBot%', 'bot', 'search', 'MojeekBot', NULL, 80, NULL),
		('%Qwantify%', 'bot', 'search', 'Qwantify', NULL, 80, NULL),
		-- AI and data crawlers without published addresses
		('%Bytespider%', 'bot', 'ai', 'Bytespider', NULL, 80, NULL),
		('%TikTokSpider%', 'bot', 'ai', 'TikTokSpider', NULL, 80, NULL),
		('%Amazonbot%', 'bot', 'ai', 'Amazonbot', NULL, 80, NULL),
		('%meta-externalagent%', 'bot', 'ai', 'Meta-ExternalAgent', NULL, 80, NULL),
		('%meta-externalfetcher%', 'bot', 'ai', 'Meta-ExternalFetcher', NULL, 80, NULL),
		('%FacebookBot%', 'bot', 'ai', 'FacebookBot', NULL, 80, NULL),
		('%cohere-ai%', 'bot', 'ai', 'cohere-ai', NULL, 80, NULL),
		('%cohere-training-data-crawler%', 'bot', 'ai', 'Cohere', NULL, 80, NULL),
		('%MistralAI-User%', 'bot', 'ai', 'MistralAI-User', NULL, 80, NULL),
		('%Diffbot%', 'bot', 'ai', 'Diffbot', NULL, 80, NULL),
		('%ImagesiftBot%', 'bot', 'ai', 'ImagesiftBot', NULL, 80, NULL),
		('%omgili%', 'bot', 'ai', 'Webz.io', NULL, 80, NULL),
		('%Timpibot%', 'bot', 'ai', 'Timpibot', NULL, 80, NULL),
		('%YouBot%', 'bot', 'ai', 'YouBot', NULL, 80, NULL),
		('%PanguBot%', 'bot', 'ai', 'PanguBot', NULL, 80, NULL),
		('%Kangaroo+Bot%', 'bot', 'ai', 'Kangaroo Bot', NULL, 80, NULL),
		('%Ai2Bot%', 'bot', 'ai', 'Ai2Bot', NULL, 80, NULL),
		('%iaskspider%', 'bot', 'ai', 'iAsk', NULL, 80, NULL),
		('%PhindBot%', 'bot', 'ai', 'PhindBot', NULL, 80, NULL),
		-- link previews and social: bots, but fetching pages people share; never malicious ('allow')
		('%facebookexternalhit%', 'allow', 'social', 'Facebook link preview', NULL, 80, NULL),
		('%facebookcatalog%', 'allow', 'social', 'Facebook catalog', NULL, 80, NULL),
		('%Twitterbot%', 'allow', 'social', 'Twitterbot', NULL, 80, NULL),
		('%LinkedInBot%', 'allow', 'social', 'LinkedInBot', NULL, 80, NULL),
		('%Slackbot%', 'allow', 'social', 'Slackbot', NULL, 80, NULL),
		('%Slack-ImgProxy%', 'allow', 'social', 'Slack image proxy', NULL, 80, NULL),
		('%Discordbot%', 'allow', 'social', 'Discordbot', NULL, 80, NULL),
		('%TelegramBot%', 'allow', 'social', 'TelegramBot', NULL, 80, NULL),
		('%WhatsApp/%', 'allow', 'social', 'WhatsApp link preview', NULL, 80, NULL),
		('%Pinterestbot%', 'allow', 'social', 'Pinterestbot', NULL, 80, NULL),
		('%redditbot%', 'allow', 'social', 'redditbot', NULL, 80, NULL),
		('%Embedly%', 'allow', 'social', 'Embedly', NULL, 80, NULL),
		('%Iframely%', 'allow', 'social', 'Iframely', NULL, 80, NULL),
		('%SkypeUriPreview%', 'allow', 'social', 'Skype link preview', NULL, 80, NULL),
		('%MicrosoftPreview%', 'allow', 'social', 'Microsoft link preview', NULL, 80, NULL),
		('%vkShare%', 'allow', 'social', 'VK link preview', NULL, 80, NULL),
		('%Mastodon/%', 'allow', 'social', 'Mastodon link preview', NULL, 80, NULL),
		('%meta-externalagent%', 'allow', 'social', 'Meta-ExternalAgent', NULL, 90, NULL),
		('%meta-externalfetcher%', 'allow', 'social', 'Meta-ExternalFetcher', NULL, 90, NULL),
		('%meta-webindexer%', 'allow', 'social', 'Meta web indexer', NULL, 90, NULL),
		('%HubSpot%', 'allow', 'social', 'HubSpot', NULL, 80, NULL),
		('Amazon[+ ]Simple[+ ]Notification[+ ]Service%', 'allow', 'fetcher', 'Amazon SNS', NULL, 80, 'Notifications sent to your own endpoints'),
		-- SEO tools
		('%SemrushBot%', 'bot', 'seo', 'SemrushBot', NULL, 80, NULL),
		('%AhrefsBot%', 'bot', 'seo', 'AhrefsBot', NULL, 80, NULL),
		('%AhrefsSiteAudit%', 'bot', 'seo', 'AhrefsSiteAudit', NULL, 80, NULL),
		('%MJ12bot%', 'bot', 'seo', 'MJ12bot', NULL, 80, NULL),
		('%DotBot%', 'bot', 'seo', 'DotBot', NULL, 80, NULL),
		('%DataForSeoBot%', 'bot', 'seo', 'DataForSeoBot', NULL, 80, NULL),
		('%BLEXBot%', 'bot', 'seo', 'BLEXBot', NULL, 80, NULL),
		('%serpstatbot%', 'bot', 'seo', 'serpstatbot', NULL, 80, NULL),
		('%SEOkicks%', 'bot', 'seo', 'SEOkicks', NULL, 80, NULL),
		('%Screaming+Frog%', 'bot', 'seo', 'Screaming Frog', NULL, 80, NULL),
		('%rogerbot%', 'bot', 'seo', 'Moz rogerbot', NULL, 80, NULL),
		('%SiteAuditBot%', 'bot', 'seo', 'SiteAuditBot', NULL, 80, NULL),
		('%Barkrowler%', 'bot', 'seo', 'Barkrowler', NULL, 80, NULL),
		('%MegaIndex%', 'bot', 'seo', 'MegaIndex', NULL, 80, NULL),
		('%Seekport%', 'bot', 'seo', 'Seekport', NULL, 80, NULL),
		('%Mediatoolkitbot%', 'bot', 'seo', 'Mediatoolkit', NULL, 80, NULL),
		-- archives
		('%ia_archiver%', 'bot', 'archive', 'Alexa / Internet Archive', NULL, 80, NULL),
		('%archive.org_bot%', 'bot', 'archive', 'Internet Archive', NULL, 80, NULL),
		('%heritrix%', 'bot', 'archive', 'Heritrix', NULL, 80, NULL),
		-- uptime and performance monitoring
		('%UptimeRobot%', 'bot', 'monitoring', 'UptimeRobot', NULL, 80, NULL),
		('%Pingdom%', 'bot', 'monitoring', 'Pingdom', NULL, 80, NULL),
		('%StatusCake%', 'bot', 'monitoring', 'StatusCake', NULL, 80, NULL),
		('%Site24x7%', 'bot', 'monitoring', 'Site24x7', NULL, 80, NULL),
		('%DatadogSynthetics%', 'bot', 'monitoring', 'Datadog Synthetics', NULL, 80, NULL),
		('%Better+Uptime%', 'bot', 'monitoring', 'Better Stack', NULL, 80, NULL),
		('%Uptime-Kuma%', 'bot', 'monitoring', 'Uptime Kuma', NULL, 80, NULL),
		('%Uptimebot%', 'bot', 'monitoring', 'Uptimebot', NULL, 80, NULL),
		('%NewRelicPinger%', 'bot', 'monitoring', 'New Relic', NULL, 80, NULL),
		('%GTmetrix%', 'bot', 'monitoring', 'GTmetrix', NULL, 80, NULL),
		('%PTST/%', 'bot', 'monitoring', 'WebPageTest', NULL, 80, NULL),
		('%Lighthouse%', 'bot', 'monitoring', 'Lighthouse', NULL, 80, NULL),
		('%Zabbix%', 'bot', 'monitoring', 'Zabbix', NULL, 80, NULL),
		('%Nagios%', 'bot', 'monitoring', 'Nagios', NULL, 80, NULL),
		('%check_http%', 'bot', 'monitoring', 'Nagios check_http', NULL, 80, NULL),
		-- headless browsers and browser automation
		('%HeadlessChrome%', 'bot', 'headless', 'Headless Chrome', NULL, 80, NULL),
		('%Headless%', 'bot', 'headless', 'Headless browser', NULL, 70, NULL),
		('%PhantomJS%', 'bot', 'headless', 'PhantomJS', NULL, 80, NULL),
		('%SlimerJS%', 'bot', 'headless', 'SlimerJS', NULL, 80, NULL),
		('%puppeteer%', 'bot', 'headless', 'Puppeteer', NULL, 80, NULL),
		('%Playwright%', 'bot', 'headless', 'Playwright', NULL, 80, NULL),
		('%Selenium%', 'bot', 'headless', 'Selenium', NULL, 80, NULL),
		('%Cypress/%', 'bot', 'headless', 'Cypress', NULL, 80, NULL),
		-- a crawler's name added inside Chrome's "(KHTML, like Gecko; ...)", which browsers never do
		-- (lower priority, so bingbot and other named bots that do this keep their own rules)
		('%KHTML,[+ ]like[+ ]Gecko;%', 'bot', 'generic', 'Named crawler in a browser user agent', NULL, 40, NULL),
		-- commercial crawlers copying whole catalogs: malicious, so they're blocked
		('%GeedoShopProductFinder%', 'malicious', 'generic', 'Geedo shop product finder', NULL, 90, 'Crawls whole product catalogs'),
		-- HTTP libraries and command-line tools
		('%Go-http-client%', 'bot', 'library', 'Go http client', NULL, 80, NULL),
		('%okhttp%', 'bot', 'library', 'OkHttp', NULL, 80, NULL),
		('%axios/%', 'bot', 'library', 'axios', NULL, 80, NULL),
		('%node-fetch%', 'bot', 'library', 'node-fetch', NULL, 80, NULL),
		('%undici%', 'bot', 'library', 'undici (Node.js fetch)', NULL, 80, NULL),
		('%libwww-perl%', 'bot', 'library', 'libwww-perl', NULL, 80, NULL),
		('%LWP::%', 'bot', 'library', 'Perl LWP', NULL, 80, NULL),
		('%Apache-HttpClient%', 'bot', 'library', 'Apache HttpClient', NULL, 80, NULL),
		('%Jakarta+Commons%', 'bot', 'library', 'Jakarta Commons HttpClient', NULL, 80, NULL),
		('%PostmanRuntime%', 'bot', 'library', 'Postman', NULL, 80, NULL),
		('%insomnia/%', 'bot', 'library', 'Insomnia', NULL, 80, NULL),
		('%HTTPie%', 'bot', 'library', 'HTTPie', NULL, 80, NULL),
		('%GuzzleHttp%', 'bot', 'library', 'Guzzle (PHP)', NULL, 80, NULL),
		('%Faraday%', 'bot', 'library', 'Faraday (Ruby)', NULL, 80, NULL),
		('%RestSharp%', 'bot', 'library', 'RestSharp (.NET)', NULL, 80, NULL),
		('%reqwest/%', 'bot', 'library', 'reqwest (Rust)', NULL, 80, NULL),
		('%aiohttp%', 'bot', 'library', 'aiohttp (Python)', NULL, 80, NULL),
		('%httpx%', 'bot', 'library', 'httpx (Python)', NULL, 80, NULL),
		('%urllib%', 'bot', 'library', 'urllib (Python)', NULL, 80, NULL),
		('%Scrapy%', 'bot', 'library', 'Scrapy', NULL, 80, NULL),
		('%colly%', 'bot', 'library', 'Colly (Go)', NULL, 80, NULL),
		('%Mechanize%', 'bot', 'library', 'Mechanize', NULL, 80, NULL),
		('%HTTrack%', 'bot', 'library', 'HTTrack', NULL, 80, NULL),
		('%Nutch%', 'bot', 'library', 'Apache Nutch', NULL, 80, NULL),
		('%PycURL%', 'bot', 'library', 'PycURL', NULL, 80, NULL),
		('%Deno/%', 'bot', 'library', 'Deno', NULL, 80, NULL),
		('%WinHttp%', 'bot', 'library', 'WinHTTP', NULL, 80, NULL),
		('%Microsoft-CryptoAPI%', 'bot', 'library', 'Windows CryptoAPI', NULL, 80, NULL),
		('%http-client%', 'bot', 'library', NULL, NULL, 10, NULL),
		('%httpclient%', 'bot', 'library', NULL, NULL, 10, NULL),
		('%scraper%', 'bot', 'generic', NULL, NULL, 10, NULL),
		-- the original fn_isHuman list
		('%bot%', 'bot', 'generic', NULL, NULL, 10, 'Original fn_isHuman pattern'),
		('%spider%', 'bot', 'generic', NULL, NULL, 10, 'Original fn_isHuman pattern'),
		('%linkwalker%', 'bot', 'generic', 'LinkWalker', NULL, 10, 'Original fn_isHuman pattern'),
		('%archiver%', 'bot', 'archive', NULL, NULL, 10, 'Original fn_isHuman pattern'),
		('%crawl%', 'bot', 'generic', NULL, NULL, 10, 'Original fn_isHuman pattern'),
		('%seeker%', 'bot', 'generic', NULL, NULL, 10, 'Original fn_isHuman pattern'),
		('%bigbrother%', 'bot', 'monitoring', 'Big Brother', NULL, 10, 'Original fn_isHuman pattern'),
		('%gomezagent%', 'bot', 'monitoring', 'Gomez', NULL, 10, 'Original fn_isHuman pattern'),
		('%index%', 'bot', 'generic', NULL, NULL, 10, 'Original fn_isHuman pattern; broad'),
		('%slurp%', 'bot', 'search', 'Yahoo Slurp', NULL, 10, 'Original fn_isHuman pattern'),
		('%ask.com%', 'bot', 'search', 'Ask.com', NULL, 10, 'Original fn_isHuman pattern'),
		('%ocelli%', 'bot', 'generic', 'Ocelli', NULL, 10, 'Original fn_isHuman pattern'),
		('%wget%', 'bot', 'library', 'Wget', NULL, 10, 'Original fn_isHuman pattern'),
		('%hobbit%', 'bot', 'monitoring', 'Hobbit', NULL, 10, 'Original fn_isHuman pattern'),
		('%python%', 'bot', 'library', 'Python', NULL, 10, 'Original fn_isHuman pattern'),
		('%curl%', 'bot', 'library', 'curl', NULL, 10, 'Original fn_isHuman pattern'),
		('%search%', 'bot', 'generic', NULL, NULL, 10, 'Original fn_isHuman pattern; broad'),
		('%java%', 'bot', 'library', 'Java', NULL, 10, 'Original fn_isHuman pattern'),
		('%RPT-HTTPClient%', 'bot', 'library', 'RPT HTTPClient', NULL, 10, 'Original fn_isHuman pattern'),
		('%internal+zero-knowledge+agent%', 'bot', 'generic', NULL, NULL, 10, 'Original fn_isHuman pattern'),
		-- the original "malicious" words from pr_importWeblogs
		('%bot%', 'malicious', 'generic', NULL, NULL, 5, 'Original isMalicious pattern'),
		('%service%', 'malicious', 'generic', NULL, NULL, 5, 'Original isMalicious pattern'),
		('%crawl%', 'malicious', 'generic', NULL, NULL, 5, 'Original isMalicious pattern'),
		('%python%', 'malicious', 'library', NULL, NULL, 5, 'Original isMalicious pattern'),
		('%curl%', 'malicious', 'library', NULL, NULL, 5, 'Original isMalicious pattern'),
		-- browsers retired years ago: almost always a bot pretending
		('%MSIE+%', 'bot', 'outdated', 'Internet Explorer', NULL, 20, 'IE is retired; real visitors are vanishingly rare'),
		('%Trident/%', 'bot', 'outdated', 'Internet Explorer', NULL, 20, 'IE is retired; real visitors are vanishingly rare'),
		('Opera/%', 'bot', 'outdated', 'Opera (Presto)', NULL, 20, 'Opera 12 and earlier, retired in 2013'),
		('%Windows[+ ]NT[+ ]5.%', 'bot', 'outdated', 'Windows XP', NULL, 20, 'No current browser runs on Windows XP'),
		-- stops at "AppleWebKit/537.36": real browsers always go on to name themselves
		('%AppleWebKit/[0-9][0-9][0-9].[0-9][0-9]', 'bot', 'generic', 'Truncated browser user agent', NULL, 30, 'Ends at AppleWebKit/'),
		-- attacks in the user agent itself: no real browser or legitimate bot sends any of these.
		-- IIS logs write spaces as '+', so [+ ] stands for a space.
		-- SQL injection
		('''%', 'malicious', 'scanner', 'SQL injection in the user agent', NULL, 95, 'Starts with a quote'),
		('%[+ ]union[+ ]%select%', 'malicious', 'scanner', 'SQL injection in the user agent', NULL, 95, 'UNION ... SELECT'),
		('%sleep(%', 'malicious', 'scanner', 'SQL injection in the user agent', NULL, 95, 'Time-based: SLEEP()'),
		('%benchmark(%', 'malicious', 'scanner', 'SQL injection in the user agent', NULL, 95, 'Time-based: BENCHMARK()'),
		('%waitfor[+ ]delay%', 'malicious', 'scanner', 'SQL injection in the user agent', NULL, 95, 'Time-based: WAITFOR DELAY'),
		('%pg[_]sleep%', 'malicious', 'scanner', 'SQL injection in the user agent', NULL, 95, 'Time-based: pg_sleep'),
		('%dbms[_]pipe%', 'malicious', 'scanner', 'SQL injection in the user agent', NULL, 95, 'Time-based: Oracle'),
		('%xp[_]cmdshell%', 'malicious', 'scanner', 'SQL injection in the user agent', NULL, 95, 'xp_cmdshell'),
		('%information[_]schema%', 'malicious', 'scanner', 'SQL injection in the user agent', NULL, 95, 'Schema discovery'),
		('%@@version%', 'malicious', 'scanner', 'SQL injection in the user agent', NULL, 95, 'Version discovery'),
		('%extractvalue(%', 'malicious', 'scanner', 'SQL injection in the user agent', NULL, 95, 'Error-based'),
		('%concat(0x%', 'malicious', 'scanner', 'SQL injection in the user agent', NULL, 95, 'Error-based'),
		('%[+ ]or[+ ]1=1%', 'malicious', 'scanner', 'SQL injection in the user agent', NULL, 95, 'OR 1=1'),
		-- Log4Shell and other template injection: any ${ or {{ }} (and ${ URL-encoded)
		('%${%', 'malicious', 'scanner', 'Log4Shell in the user agent', NULL, 95, '${jndi:...} and its disguises'),
		('%[%]24[%]7b%', 'malicious', 'scanner', 'Log4Shell in the user agent', NULL, 95, '${ URL-encoded'),
		('%{{%}}%', 'malicious', 'scanner', 'Template injection in the user agent', NULL, 95, '{{7*7}} probes'),
		-- Shellshock and command injection
		('%()[+ ]{%', 'malicious', 'scanner', 'Shellshock in the user agent', NULL, 95, '() { :;}; ...'),
		('%/bin/sh%', 'malicious', 'scanner', 'Command injection in the user agent', NULL, 95, NULL),
		('%/bin/bash%', 'malicious', 'scanner', 'Command injection in the user agent', NULL, 95, NULL),
		('%cmd.exe%', 'malicious', 'scanner', 'Command injection in the user agent', NULL, 95, NULL),
		('%$(%', 'malicious', 'scanner', 'Command injection in the user agent', NULL, 95, 'Shell command substitution'),
		('%;wget[+ ]%', 'malicious', 'scanner', 'Command injection in the user agent', NULL, 95, 'Download and run'),
		('%|wget[+ ]%', 'malicious', 'scanner', 'Command injection in the user agent', NULL, 95, 'Download and run'),
		-- path traversal
		('%../..%', 'malicious', 'scanner', 'Path traversal in the user agent', NULL, 95, NULL),
		('%..\..%', 'malicious', 'scanner', 'Path traversal in the user agent', NULL, 95, NULL),
		('%/etc/passwd%', 'malicious', 'scanner', 'Path traversal in the user agent', NULL, 95, NULL),
		('%win.ini%', 'malicious', 'scanner', 'Path traversal in the user agent', NULL, 95, NULL),
		-- PHP code injection
		('%<?php%', 'malicious', 'scanner', 'Code injection in the user agent', NULL, 95, NULL),
		('%base64[_]decode(%', 'malicious', 'scanner', 'Code injection in the user agent', NULL, 95, NULL),
		('%eval(%', 'malicious', 'scanner', 'Code injection in the user agent', NULL, 95, NULL),
		('%shell[_]exec(%', 'malicious', 'scanner', 'Code injection in the user agent', NULL, 95, NULL),
		('%passthru(%', 'malicious', 'scanner', 'Code injection in the user agent', NULL, 95, NULL),
		('%phpinfo(%', 'malicious', 'scanner', 'Code injection in the user agent', NULL, 95, NULL),
		('%md5(%', 'malicious', 'scanner', 'Code injection in the user agent', NULL, 95, 'die(md5(...)) probes'),
		-- cross-site scripting
		('%<script%', 'malicious', 'scanner', 'Cross-site scripting in the user agent', NULL, 95, NULL),
		('%javascript:%', 'malicious', 'scanner', 'Cross-site scripting in the user agent', NULL, 95, NULL),
		('%onerror=%', 'malicious', 'scanner', 'Cross-site scripting in the user agent', NULL, 95, NULL),
		('%onload=%', 'malicious', 'scanner', 'Cross-site scripting in the user agent', NULL, 95, NULL),
		('%<svg%', 'malicious', 'scanner', 'Cross-site scripting in the user agent', NULL, 95, NULL),
		('%<iframe%', 'malicious', 'scanner', 'Cross-site scripting in the user agent', NULL, 95, NULL),
		('%alert(%', 'malicious', 'scanner', 'Cross-site scripting in the user agent', NULL, 95, NULL),
		-- your own crawlers: bots, never malicious
		('%ItchyCody%', 'allow', 'own', 'ItchyCody', NULL, 100, 'TTS crawler'),
		-- people, whatever else matches
		('%CUBOT%', 'human', NULL, NULL, NULL, 100, 'CUBOT phones; %bot% matched them'),
		-- media and podcast players: people listening, though not browsers
		('%AppleCoreMedia%', 'human', 'media', NULL, NULL, 100, 'Apple media playback'),
		('%iTunes%', 'human', 'media', NULL, NULL, 100, NULL),
		('%Podcasts/%', 'human', 'media', NULL, NULL, 100, 'Apple Podcasts'),
		('%Overcast/%', 'human', 'media', NULL, NULL, 100, NULL),
		('%PocketCasts%', 'human', 'media', NULL, NULL, 100, NULL),
		('%Spotify/%', 'human', 'media', NULL, NULL, 100, NULL),
		('%stagefright%', 'human', 'media', NULL, NULL, 100, 'Android media playback')

	update r
		set category = t.category, botName = t.botName, claimsFamily = t.claimsFamily, priority = t.priority,
			notes = t.notes, dateModified = getdate()
		from dm_userAgentRule r
		join @tRules t on t.pattern = r.pattern and t.ruleAction = r.ruleAction
		where r.isSeed = 1
			and (isnull(r.category, '') <> isnull(t.category, '') or isnull(r.botName, '') <> isnull(t.botName, '')
				or isnull(r.claimsFamily, '') <> isnull(t.claimsFamily, '') or r.priority <> t.priority
				or isnull(r.notes, '') <> isnull(t.notes, ''))

	insert into dm_userAgentRule (pattern, ruleAction, category, botName, claimsFamily, priority, notes, isSeed)
	select t.pattern, t.ruleAction, t.category, t.botName, t.claimsFamily, t.priority, t.notes, 1
		from @tRules t
		where not exists (select 1 from dm_userAgentRule r (nolock) where r.pattern = t.pattern and r.ruleAction = t.ruleAction)

	-- seed rules dropped or changed in this version (e.g. 'bot' that became 'allow'): switch them off.
	-- Rules you added yourself (isSeed = 0) are never touched.
	update r
		set isEnabled = 0, dateModified = getdate()
		from dm_userAgentRule r
		where r.isSeed = 1 and r.isEnabled = 1
			and not exists (select 1 from @tRules t where t.pattern = r.pattern and t.ruleAction = r.ruleAction)

	-- ********************************************************************************************
	-- Network types by ASN: the largest residential, mobile and hosting networks
	-- ********************************************************************************************
	declare @tAsn table (asn int, networkType varchar(20), asnName varchar(200))

	insert into @tAsn values
		-- datacenter and hosting
		(16509, 'datacenter', 'Amazon'), (14618, 'datacenter', 'Amazon'), (15169, 'datacenter', 'Google'),
		(396982, 'datacenter', 'Google Cloud'), (8075, 'datacenter', 'Microsoft'), (14061, 'datacenter', 'DigitalOcean'),
		(16276, 'datacenter', 'OVH'), (24940, 'datacenter', 'Hetzner'), (63949, 'datacenter', 'Akamai Linode'),
		(20473, 'datacenter', 'Vultr'), (51167, 'datacenter', 'Contabo'), (45102, 'datacenter', 'Alibaba Cloud'),
		(132203, 'datacenter', 'Tencent Cloud'), (31898, 'datacenter', 'Oracle Cloud'), (60781, 'datacenter', 'Leaseweb'),
		(9009, 'datacenter', 'M247'), (12876, 'datacenter', 'Scaleway'), (8560, 'datacenter', 'IONOS'),
		(47583, 'datacenter', 'Hostinger'), (36352, 'datacenter', 'ColoCrossing'), (53667, 'datacenter', 'FranTech / BuyVM'),
		(212238, 'datacenter', 'Datacamp'), (35916, 'datacenter', 'MultaCom'), (46606, 'datacenter', 'Unified Layer'),
		(26496, 'datacenter', 'GoDaddy'), (40021, 'datacenter', 'Contabo US'), (49981, 'datacenter', 'WorldStream'),
		-- hosting networks seen in December 2026 traffic
		(4229, 'datacenter', 'Zenlayer'), (21859, 'datacenter', 'Zenlayer'), (62610, 'datacenter', 'Zenlayer'),
		(150436, 'datacenter', 'BytePlus'), (45090, 'datacenter', 'Tencent Cloud'),
		(62240, 'datacenter', 'Clouvider'), (60068, 'datacenter', 'Datacamp'),
		(394380, 'datacenter', 'Leaseweb USA'), (395954, 'datacenter', 'Leaseweb USA'), (396362, 'datacenter', 'Leaseweb USA'),
		(393886, 'datacenter', 'Leaseweb USA'), (205544, 'datacenter', 'Leaseweb UK'), (32613, 'datacenter', 'Leaseweb Canada'),
		(207990, 'datacenter', 'HostRoyale'), (203020, 'datacenter', 'HostRoyale'),
		(401152, 'datacenter', 'Ace Data Centers'), (11798, 'datacenter', 'Ace Data Centers'), (25868, 'datacenter', 'Ace Data Centers'),
		(26519, 'datacenter', 'Ace Data Centers'), (26639, 'datacenter', 'Ace Data Centers'), (26643, 'datacenter', 'Ace Data Centers'),
		(30058, 'datacenter', 'FDCservers'), (207957, 'datacenter', 'SERV.HOST'), (19318, 'datacenter', 'Interserver'),
		(54290, 'datacenter', 'HostPapa'), (32934, 'datacenter', 'Meta crawlers'), (211590, 'datacenter', 'Bucklog'),
		(206092, 'datacenter', 'F.N.S. Holdings'), (29066, 'datacenter', 'velia.net'), (50300, 'datacenter', 'CustodianDC'),
		(197170, 'datacenter', 'TechTies'), (29134, 'datacenter', 'Webglobe'), (218688, 'datacenter', 'WULDI'),
		-- consumer networks seen in December 2026 traffic
		(45899, 'residential', 'VNPT'), (7552, 'residential', 'Viettel'), (22927, 'residential', 'Telefonica de Argentina'),
		(27699, 'residential', 'Telefonica Brasil'), (6079, 'residential', 'RCN'),
		-- privacy relays and consumer VPN egress: many people behind shared addresses
		(13335, 'privacy-relay', 'Cloudflare (WARP, Private Relay)'),
		-- business security proxies: people, but at work
		(22616, 'business', 'Zscaler'), (53813, 'business', 'Zscaler'), (62044, 'business', 'Zscaler'),
		-- US residential
		(7922, 'residential', 'Comcast'), (20115, 'residential', 'Charter'), (11427, 'residential', 'Charter'),
		(10796, 'residential', 'Charter'), (11426, 'residential', 'Charter'), (12271, 'residential', 'Charter'),
		(20001, 'residential', 'Charter'), (33363, 'residential', 'Charter'), (7018, 'residential', 'AT&T'),
		(22773, 'residential', 'Cox'), (701, 'residential', 'Verizon'), (5650, 'residential', 'Frontier'),
		(6128, 'residential', 'Optimum'), (19108, 'residential', 'Suddenlink'), (30036, 'residential', 'Mediacom'),
		(12083, 'residential', 'WOW'), (16591, 'residential', 'Google Fiber'), (14593, 'residential', 'Starlink'),
		(7155, 'residential', 'Viasat'), (6181, 'residential', 'Cincinnati Bell'), (11492, 'residential', 'Sparklight'),
		-- US mobile
		(21928, 'mobile', 'T-Mobile'), (6167, 'mobile', 'Verizon Wireless'), (22394, 'mobile', 'Verizon Wireless'),
		(20057, 'mobile', 'AT&T Mobility'),
		-- Canada, UK, Europe, Asia-Pacific
		(812, 'residential', 'Rogers'), (577, 'residential', 'Bell Canada'), (6327, 'residential', 'Shaw'),
		(852, 'residential', 'Telus'), (2856, 'residential', 'BT'), (5089, 'residential', 'Virgin Media'),
		(5607, 'residential', 'Sky UK'), (3320, 'residential', 'Deutsche Telekom'), (3215, 'residential', 'Orange'),
		(12322, 'residential', 'Free'), (3352, 'residential', 'Telefonica Spain'), (6739, 'residential', 'Vodafone Spain'),
		(1136, 'residential', 'KPN'), (4134, 'residential', 'China Telecom'), (4837, 'residential', 'China Unicom'),
		(9808, 'mobile', 'China Mobile'), (55836, 'mobile', 'Reliance Jio'), (45609, 'mobile', 'Bharti Airtel Mobile'),
		(4766, 'residential', 'Korea Telecom'), (2516, 'residential', 'KDDI'), (17676, 'residential', 'SoftBank'),
		(1221, 'residential', 'Telstra'), (7545, 'residential', 'TPG'), (8151, 'residential', 'Telmex')

	update a
		set networkType = t.networkType, asnName = t.asnName
		from dm_asnType a
		join @tAsn t on t.asn = a.asn
		where a.isSeed = 1

	insert into dm_asnType (asn, networkType, asnName, isSeed)
	select t.asn, t.networkType, t.asnName, 1
		from @tAsn t
		where not exists (select 1 from dm_asnType a (nolock) where a.asn = t.asn)

	-- words in a network's registered name that suggest its kind (higher priority wins)
	declare @tKeywords table (keyword varchar(100), networkType varchar(20), priority int)

	insert into @tKeywords values
		('HOSTING', 'datacenter', 90), ('CLOUD', 'datacenter', 80), ('DATACENTER', 'datacenter', 90),
		('DATA CENTER', 'datacenter', 90), ('DATA-CENTER', 'datacenter', 90), ('SERVER', 'datacenter', 70),
		('VPS', 'datacenter', 90), ('COLOCATION', 'datacenter', 80), ('DEDICATED', 'datacenter', 70), ('HOSTER', 'datacenter', 90),
		('VPN', 'datacenter', 85), ('PROXY', 'datacenter', 85),
		('MOBILE', 'mobile', 60), ('WIRELESS', 'mobile', 60), ('CELLULAR', 'mobile', 60),
		('BROADBAND', 'residential', 40), ('CABLE', 'residential', 40), ('DSL', 'residential', 40), ('FIBER', 'residential', 30),
		('FIBRE', 'residential', 30), ('TELECOM', 'residential', 20), ('TELEKOM', 'residential', 20), ('TELECOMUNICA', 'residential', 20),
		('INTERNET SERVICE', 'residential', 20), ('RESIDENTIAL', 'residential', 50),
		('IDC', 'datacenter', 85)	-- Chinese hosting networks (e.g. "CHINANET ... IDC network")

	update k
		set networkType = t.networkType, priority = t.priority
		from dm_asnKeyword k
		join @tKeywords t on t.keyword = k.keyword
		where k.isSeed = 1

	insert into dm_asnKeyword (keyword, networkType, priority, isSeed)
	select t.keyword, t.networkType, t.priority, 1
		from @tKeywords t
		where not exists (select 1 from dm_asnKeyword k (nolock) where k.keyword = t.keyword)

	-- ********************************************************************************************
	-- Settings, added when missing
	-- ********************************************************************************************
	insert into notification.dbo.dm_settings (settingName, settingValue)
	select v.settingName, v.settingValue
		from (values
			('Bot Detection - Unblock Residential After Days', '30'),
			('Bot Detection - Datacenter IPs Are Not Human', '1'),
			('Bot Detection - Outdated Browser Versions', '8'),
			('Bot Detection - Outdated Mobile Browser Versions', '24'),
			('Bot Detection - Outdated Safari Versions', '8'),
			('Bot Detection - Safari Major Version', '0'),
			('Bot Detection - Require Engagement', '1'),
			('Bot Detection - Farm Agent Addresses', '25'),
			('Bot Detection - Farm Agent Engaged Percent', '20'),
			('Bot Detection - Reclassify IP After Days', '7'),
			('Bot Detection - Chrome Major Version', '0'),
			('Bot Detection - Firefox Major Version', '0'),
			('Bot Detection - Non-Browser Clients Are Not Human', '1'),
			('Bot Detection - Bot List Max Age Hours', '168')
			) v (settingName, settingValue)
		where not exists (select 1 from notification.dbo.dm_settings s (nolock) where s.settingName = v.settingName)
end
GO
