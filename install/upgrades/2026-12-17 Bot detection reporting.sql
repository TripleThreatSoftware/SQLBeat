-- ================================================================================================
-- SQLBeat upgrade, December 17 2026: better bot detection for reporting
--
-- For an installation that has the December 16 bot detection upgrade. Safe to run more than
-- once. Run it in SSMS or with sqlcmd, as a sysadmin. Pause the "Monitor - Weblogs - Import
-- Weblogs" job while it runs: it replaces pr_importWeblogs.
--
--   fn_ipToBinary             understands addresses with a port (1.2.3.4:51234, [v6]:443), as
--                             reverse proxies write X-Forwarded-For
--   fn_classifyUserAgent    \  desktop Chrome and Firefox: outdated at 8 versions behind (was 24);
--   pr_userAgents_reclassify /  phones and tablets keep 24; Safari is checked too
--   pr_botDetection_seed      those settings, the engagement settings, 25 more hosting networks,
--                             and a rule for crawlers named inside "(KHTML, like Gecko; ...)"
--   pr_clientIP_classify      @bNewOnly = 1: classifies just the new addresses
--   pr_importWeblogs          classifies new addresses as they arrive; believes X-Forwarded-For
--                             only from your own reverse proxy (private and loopback addresses);
--                             drops its global temp tables when done
--   dm_clientIP               index ix_clientIP_networkType_ukey (networkType, ukey)
--   pr_mart_site              leaves out internal traffic and proxy duplicates, and counts a
--                             visitor as human only when they engaged (see the procedure)
--
-- Then run the one-off backfill (classification and the mart for recent days).
--
-- Generated from the object scripts in databases\ (edit those, not this file).
-- ================================================================================================
SET NOCOUNT ON
GO
USE [Weblogs]
GO
-- for pr_mart_site's internal-traffic lookups
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.dm_clientIP') AND name = N'ix_clientIP_networkType_ukey')
	CREATE NONCLUSTERED INDEX [ix_clientIP_networkType_ukey] ON [dbo].[dm_clientIP] ([networkType], [ukey]) WITH (FILLFACTOR = 80)
GO
IF OBJECT_ID(N'dbo.fn_ipToBinary') IS NOT NULL DROP FUNCTION [dbo].[fn_ipToBinary]
GO
-- ================================================================================================
-- Weblogs.dbo.fn_ipToBinary
--
-- An IPv4 or IPv6 address as 16 bytes, so that addresses of both kinds sort and compare in one
-- column: IPv6 as is, IPv4 mapped into IPv6 (::ffff:a.b.c.d). Accepts compressed IPv6 (::),
-- an embedded IPv4 tail (::ffff:1.2.3.4), brackets and a zone suffix (%eth0), and a port on an
-- IPv4 address or a bracketed IPv6 one (1.2.3.4:51234, [2001:db8::1]:443), as reverse proxies write
-- them, and a whole X-Forwarded-For list (the first address is the client's). Returns NULL for
-- anything that is not a valid address.
--
-- select dbo.fn_ipToBinary('66.249.66.1')          -- 0x00000000000000000000FFFF42F94201
-- select dbo.fn_ipToBinary('2001:4860:4801:10::1')
-- select dbo.fn_ipToBinary('203.0.113.10:59426')   -- the same as '203.0.113.10'
-- ================================================================================================
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE function [dbo].[fn_ipToBinary] (@cIP varchar(100))
returns binary(16)
as
begin
	declare @cHead varchar(100), @cTail varchar(100), @cGroup varchar(100), @cWork varchar(100)
	declare @cHeadHex varchar(40) = '', @cTailHex varchar(40) = '', @cV4 varchar(100)
	declare @nPos int, @nDouble int, @nHeadGroups int = 0, @nTailGroups int = 0, @nPass int
	declare @bV4 binary(16)

	set @cIP = ltrim(rtrim(isnull(@cIP, '')))
	-- a whole X-Forwarded-For list ('client, proxy1, proxy2'), as older rows hold: the client
	if charindex(',', @cIP) > 0
		set @cIP = ltrim(rtrim(left(@cIP, charindex(',', @cIP) - 1)))
	-- '[v6]' or '[v6]:port': the address inside the brackets
	if left(@cIP, 1) = '[' and charindex(']', @cIP) > 2
		set @cIP = substring(@cIP, 2, charindex(']', @cIP) - 2)
	-- 'a.b.c.d:port', as a reverse proxy writes X-Forwarded-For: drop the port
	if len(@cIP) - len(replace(@cIP, ':', '')) = 1 and charindex('.', @cIP) between 2 and charindex(':', @cIP)
		set @cIP = left(@cIP, charindex(':', @cIP) - 1)
	if charindex('%', @cIP) > 0
		set @cIP = left(@cIP, charindex('%', @cIP) - 1)
	if @cIP = ''
		return null

	-- IPv4: four decimal octets, 0 to 255
	if charindex(':', @cIP) = 0
	begin
		if @cIP like '%[^0-9.]%'
			or len(@cIP) - len(replace(@cIP, '.', '')) <> 3
			or @cIP like '%..%' or left(@cIP, 1) = '.' or right(@cIP, 1) = '.'
			or len(parsename(@cIP, 4)) > 3 or len(parsename(@cIP, 3)) > 3 or len(parsename(@cIP, 2)) > 3 or len(parsename(@cIP, 1)) > 3
			return null

		-- every octet is now one to three digits, so CONVERT is safe (a separate statement, because
		-- SQL Server doesn't promise to evaluate the checks above before these)
		if convert(int, parsename(@cIP, 4)) > 255 or convert(int, parsename(@cIP, 3)) > 255
			or convert(int, parsename(@cIP, 2)) > 255 or convert(int, parsename(@cIP, 1)) > 255
			return null

		return convert(binary(16), 0x00000000000000000000FFFF
			+ convert(binary(1), convert(tinyint, parsename(@cIP, 4)))
			+ convert(binary(1), convert(tinyint, parsename(@cIP, 3)))
			+ convert(binary(1), convert(tinyint, parsename(@cIP, 2)))
			+ convert(binary(1), convert(tinyint, parsename(@cIP, 1))))
	end

	-- IPv6
	if @cIP like '%[^0-9a-fA-F:.]%'
		return null

	-- an embedded IPv4 tail becomes the last two hex groups
	if charindex('.', @cIP) > 0
	begin
		set @nPos = len(@cIP) - charindex(':', reverse(@cIP)) + 1	-- the last colon
		set @cV4 = substring(@cIP, @nPos + 1, 100)
		set @bV4 = dbo.fn_ipToBinary(@cV4)
		if @bV4 is null or charindex(':', @cV4) > 0
			return null
		set @cIP = left(@cIP, @nPos)
			+ convert(varchar(4), substring(@bV4, 13, 2), 2) + ':'
			+ convert(varchar(4), substring(@bV4, 15, 2), 2)
	end

	-- at most one '::'
	set @nDouble = charindex('::', @cIP)
	if @nDouble > 0 and charindex('::', @cIP, @nDouble + 1) > 0
		return null

	if @nDouble > 0
	begin
		set @cHead = left(@cIP, @nDouble - 1)
		set @cTail = substring(@cIP, @nDouble + 2, 100)
	end
	else
	begin
		set @cHead = @cIP
		set @cTail = ''
	end

	-- each side: groups of one to four hex digits separated by single colons
	set @nPass = 1
	while @nPass <= 2
	begin
		set @cWork = case when @nPass = 1 then @cHead else @cTail end

		while len(@cWork) > 0
		begin
			set @nPos = charindex(':', @cWork)
			if @nPos = 0
			begin
				set @cGroup = @cWork
				set @cWork = ''
			end
			else
			begin
				set @cGroup = left(@cWork, @nPos - 1)
				set @cWork = substring(@cWork, @nPos + 1, 100)
				if @cWork = ''
					return null	-- a trailing single colon
			end

			if len(@cGroup) not between 1 and 4
				return null

			if @nPass = 1
			begin
				set @cHeadHex = @cHeadHex + right('0000' + @cGroup, 4)
				set @nHeadGroups = @nHeadGroups + 1
			end
			else
			begin
				set @cTailHex = @cTailHex + right('0000' + @cGroup, 4)
				set @nTailGroups = @nTailGroups + 1
			end
		end

		set @nPass = @nPass + 1
	end

	if (@nDouble = 0 and @nHeadGroups <> 8) or (@nDouble > 0 and @nHeadGroups + @nTailGroups > 7)
		return null

	return convert(binary(16), @cHeadHex + replicate('0000', 8 - @nHeadGroups - @nTailGroups) + @cTailHex, 2)
end
GO
IF OBJECT_ID(N'dbo.fn_classifyUserAgent') IS NOT NULL DROP FUNCTION [dbo].[fn_classifyUserAgent]
GO
-- ================================================================================================
-- Weblogs.dbo.fn_classifyUserAgent
--
-- Decides whether a user agent is a person or a bot, using the rules in dm_userAgentRule and the
-- bot detection settings. Used by pr_importWeblogs for each new user agent, and by fn_isHuman
-- and fn_isMaliciousUserAgent. pr_userAgents_reclassify applies the same logic, set-based, to
-- every user agent daily; keep the two in step.
--
--   1. No user agent: a bot (empty).
--   2. A 'human' rule matches: a person, whatever else matches.
--   3. A bot, malicious or allow rule matches: a bot, named by the highest priority match.
--      claimsFamily: the operator it claims to be, if it names a verifiable bot.
--      isMalicious: a 'malicious' rule matches, it claims no verifiable operator (those are
--      checked by address instead), and no 'allow' rule matches.
--   4. No rule matches: still a bot when it is
--        outdated     Chrome, Firefox or Safari too many major versions behind the current one
--                     (tracked from real traffic by pr_userAgents_reclassify): on desktops more
--                     than 'Bot Detection - Outdated Browser Versions' (8; Safari: 'Outdated
--                     Safari Versions', 8), on phones and tablets more than 'Outdated Mobile
--                     Browser Versions' (24)
--        non-browser  not a browser at all (no Mozilla/ or Opera/ prefix), unless 'Bot
--                     Detection - Non-Browser Clients Are Not Human' is 0
--        library      shorter than 25 characters, like a bare "Mozilla/5.0"
--   5. Otherwise a person.
--
-- select * from dbo.fn_classifyUserAgent('Mozilla/5.0+(compatible;+Googlebot/2.1;++http://www.google.com/bot.html)')
-- ================================================================================================
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE function [dbo].[fn_classifyUserAgent] (@cUserAgent varchar(2000))
returns @tResult table (isHuman bit, isMalicious bit, botCategory varchar(30), botName varchar(100), claimsFamily varchar(50), ukey_rule int)
as
begin
	declare @cUA varchar(2000) = ltrim(rtrim(isnull(@cUserAgent, '')))
	declare @nRule int, @cCategory varchar(30), @cBotName varchar(100), @cFamily varchar(50)
	declare @nVersion int, @nCurrent int, @nBehind int

	-- 1. nothing at all
	if @cUA in ('', '-')
	begin
		insert into @tResult values (0, 0, 'empty', 'No user agent', NULL, NULL)
		return
	end

	-- 2. a person, whatever else matches
	select top 1 @nRule = ukey
		from dm_userAgentRule (nolock)
		where isEnabled = 1 and ruleAction = 'human' and @cUA like pattern
		order by priority desc, ukey
	if @nRule is not null
	begin
		insert into @tResult values (1, 0, NULL, NULL, NULL, @nRule)
		return
	end

	-- 3. a bot, named by the most specific rule
	select top 1 @nRule = ukey, @cCategory = category, @cBotName = botName
		from dm_userAgentRule (nolock)
		where isEnabled = 1 and ruleAction in ('bot', 'malicious', 'allow') and @cUA like pattern
		order by priority desc, ukey
	if @nRule is not null
	begin
		select top 1 @cFamily = claimsFamily
			from dm_userAgentRule (nolock)
			where isEnabled = 1 and ruleAction in ('bot', 'malicious', 'allow') and claimsFamily is not null and @cUA like pattern
			order by priority desc, ukey

		insert into @tResult
		select 0,
			case when @cFamily is null
				and not exists (select 1 from dm_userAgentRule (nolock) where isEnabled = 1 and ruleAction = 'allow' and @cUA like pattern)
				and exists (select 1 from dm_userAgentRule (nolock) where isEnabled = 1 and ruleAction = 'malicious' and @cUA like pattern)
				then 1 else 0 end,
			@cCategory, @cBotName, @cFamily, @nRule
		return
	end

	-- 4. no rule: browsers too old to be real, non-browsers, bare user agents
	-- Desktop browsers update themselves, so one more than a few versions behind is almost always
	-- a bot reusing an old user agent. Phones and tablets update less reliably and get more slack.
	declare @bMobile bit = case when @cUA like '%Mobile%' or @cUA like '%Android%'
		or @cUA like '%iPhone%' or @cUA like '%iPad%' then 1 else 0 end
	set @nBehind = case when @bMobile = 1
		then dbo.fn_botSetting('Bot Detection - Outdated Mobile Browser Versions', 24)
		else dbo.fn_botSetting('Bot Detection - Outdated Browser Versions', 8) end

	set @nVersion = dbo.fn_userAgentVersion(@cUA, 'Chrome/')
	set @nCurrent = dbo.fn_botSetting('Bot Detection - Chrome Major Version', 0)
	if @nCurrent > 0 and @nVersion < @nCurrent - @nBehind
	begin
		insert into @tResult values (0, 0, 'outdated', 'Outdated Chrome', NULL, NULL)
		return
	end

	set @nVersion = dbo.fn_userAgentVersion(@cUA, 'Firefox/')
	set @nCurrent = dbo.fn_botSetting('Bot Detection - Firefox Major Version', 0)
	if @nCurrent > 0 and @nVersion < @nCurrent - @nBehind
	begin
		insert into @tResult values (0, 0, 'outdated', 'Outdated Firefox', NULL, NULL)
		return
	end

	-- Safari: its "Version/" number is Safari's own version. (Android's stock browser also says
	-- Version/4.0, and the iOS browsers built on Safari carry their own tokens, so they're left out.)
	if @cUA like '%Version/%Safari/%'
		and @cUA not like '%Chrome/%' and @cUA not like '%Chromium/%' and @cUA not like '%Android%'
		and @cUA not like '%CriOS/%' and @cUA not like '%FxiOS/%' and @cUA not like '%EdgiOS/%'
	begin
		set @nVersion = dbo.fn_userAgentVersion(@cUA, 'Version/')
		set @nCurrent = dbo.fn_botSetting('Bot Detection - Safari Major Version', 0)
		if @nCurrent > 0 and @nVersion < @nCurrent - case when @bMobile = 1 then @nBehind
				else dbo.fn_botSetting('Bot Detection - Outdated Safari Versions', 8) end
		begin
			insert into @tResult values (0, 0, 'outdated', 'Outdated Safari', NULL, NULL)
			return
		end
	end

	if dbo.fn_botSetting('Bot Detection - Non-Browser Clients Are Not Human', 1) = 1
		and @cUA not like 'Mozilla/%' and @cUA not like 'Opera/%'
	begin
		insert into @tResult values (0, 0, 'non-browser', NULL, NULL, NULL)
		return
	end

	if len(@cUA) < 25
	begin
		insert into @tResult values (0, 0, 'library', 'Bare user agent', NULL, NULL)
		return
	end

	-- 5. a person
	insert into @tResult values (1, 0, NULL, NULL, NULL, NULL)
	return
end
GO
IF OBJECT_ID(N'dbo.pr_userAgents_reclassify') IS NOT NULL DROP PROCEDURE [dbo].[pr_userAgents_reclassify]
GO
-- ================================================================================================
-- Weblogs.dbo.pr_userAgents_reclassify
--
-- Revisits every user agent in dm_userAgent with the current rules (dm_userAgentRule) and
-- settings, so that bots identified by new or changed rules are caught in old traffic too. Run
-- daily by the "Monitor - Weblogs - Bot Detection" job.
--
--   - First updates 'Bot Detection - Chrome Major Version', '... Firefox Major Version' and
--     '... Safari Major Version' to the most common major version among user agents first seen
--     in the last 30 days, which is how "outdated" is judged. They only move forward, by at most
--     12 versions a day (Safari: 3).
--   - Refreshes botCategory, botName, claimsFamily and ukey_rule on every user agent.
--   - Sets isHuman = 0 where a user agent counted as human is now identified as a bot.
--   - Sets isMalicious = 1 where a user agent now matches a malicious rule, and back to 0 where
--     it no longer does (a verified bot, say, flagged by an older, broader rule). isMalicious is
--     what the firewall blocks, so it always follows the current rules.
--   - With @bAllowReclassifyToHuman = 1, also sets isHuman = 1 where a user agent counted as a
--     bot no longer matches any bot rule (after fixing a false positive, say). Off by default:
--     this pass only ever removes traffic from the human counts.
--   - With @bPreview = 1, changes nothing: returns the user agents that would become malicious,
--     become bots (or, with @bAllowReclassifyToHuman, go back to human), with the rule behind each.
--
-- Same logic as fn_classifyUserAgent, which classifies new user agents at import; keep the two
-- in step. Changes apply to marts built from now on; rebuild older marts to restate history.
--
-- exec pr_userAgents_reclassify
-- exec pr_userAgents_reclassify @bAllowReclassifyToHuman = 1
-- exec pr_userAgents_reclassify @bPreview = 1
-- ================================================================================================
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE procedure [dbo].[pr_userAgents_reclassify] (@bAllowReclassifyToHuman bit = 0, @bPreview bit = 0)
as
begin
	set nocount on
	declare @nChrome int, @nFirefox int, @nCurrentChrome int, @nCurrentFirefox int, @nBehind int, @bNonBrowser bit
	declare @nSafari int, @nCurrentSafari int, @nBehindMobile int, @nBehindSafari int
	declare @nNewBots int, @nNewMalicious int, @nNoLongerMalicious int, @nNewHumans int = 0, @dNow datetime = getdate()

	-- ********************************************************************************************
	-- Current browser versions, from real traffic: the most common major version among user
	-- agents first seen in the last 30 days. Only moves forward, at most 12 versions at a time,
	-- so a burst of bots claiming "Chrome/999" can't make every real browser look outdated.
	-- ********************************************************************************************
	set @nCurrentChrome = dbo.fn_botSetting('Bot Detection - Chrome Major Version', 0)
	set @nCurrentFirefox = dbo.fn_botSetting('Bot Detection - Firefox Major Version', 0)
	set @nCurrentSafari = dbo.fn_botSetting('Bot Detection - Safari Major Version', 0)

	select top 1 @nChrome = v.version
		from dm_userAgent u (nolock)
		cross apply (select dbo.fn_userAgentVersion(u.userAgent, 'Chrome/') as version) v
		where u.dateAdded >= dateadd(day, -30, @dNow) and u.isHuman = 1 and v.version between 100 and 999
		group by v.version
		order by count(*) desc, v.version desc

	select top 1 @nFirefox = v.version
		from dm_userAgent u (nolock)
		cross apply (select dbo.fn_userAgentVersion(u.userAgent, 'Firefox/') as version) v
		where u.dateAdded >= dateadd(day, -30, @dNow) and u.isHuman = 1 and v.version between 100 and 999
		group by v.version
		order by count(*) desc, v.version desc

	-- Safari's own version is its "Version/" number; leave out Chromium browsers, Android's stock
	-- browser (Version/4.0) and the iOS browsers built on Safari
	select top 1 @nSafari = v.version
		from dm_userAgent u (nolock)
		cross apply (select dbo.fn_userAgentVersion(u.userAgent, 'Version/') as version) v
		where u.dateAdded >= dateadd(day, -30, @dNow) and u.isHuman = 1 and v.version between 10 and 99
			and u.userAgent like '%Version/%Safari/%' and u.userAgent not like '%Chrome/%'
			and u.userAgent not like '%Chromium/%' and u.userAgent not like '%Android%'
			and u.userAgent not like '%CriOS/%' and u.userAgent not like '%FxiOS/%' and u.userAgent not like '%EdgiOS/%'
		group by v.version
		order by count(*) desc, v.version desc

	if @nChrome > @nCurrentChrome and (@nCurrentChrome = 0 or @nChrome <= @nCurrentChrome + 12)
	begin
		set @nCurrentChrome = @nChrome
		if @bPreview = 0
			update notification.dbo.dm_settings set settingValue = convert(varchar(10), @nChrome) where settingName = 'Bot Detection - Chrome Major Version'
	end
	if @nFirefox > @nCurrentFirefox and (@nCurrentFirefox = 0 or @nFirefox <= @nCurrentFirefox + 12)
	begin
		set @nCurrentFirefox = @nFirefox
		if @bPreview = 0
			update notification.dbo.dm_settings set settingValue = convert(varchar(10), @nFirefox) where settingName = 'Bot Detection - Firefox Major Version'
	end
	-- Safari moves about one version a year: only forward, at most 3 at a time
	if @nSafari > @nCurrentSafari and (@nCurrentSafari = 0 or @nSafari <= @nCurrentSafari + 3)
	begin
		set @nCurrentSafari = @nSafari
		if @bPreview = 0
			update notification.dbo.dm_settings set settingValue = convert(varchar(10), @nSafari) where settingName = 'Bot Detection - Safari Major Version'
	end
	set @nBehind = dbo.fn_botSetting('Bot Detection - Outdated Browser Versions', 8)
	set @nBehindMobile = dbo.fn_botSetting('Bot Detection - Outdated Mobile Browser Versions', 24)
	set @nBehindSafari = dbo.fn_botSetting('Bot Detection - Outdated Safari Versions', 8)
	set @bNonBrowser = case when dbo.fn_botSetting('Bot Detection - Non-Browser Clients Are Not Human', 1) = 1 then 1 else 0 end

	-- ********************************************************************************************
	-- Classify every user agent (as fn_classifyUserAgent does, one at a time)
	-- ********************************************************************************************
	create table #ua (
		ukey int primary key, userAgent varchar(2000),
		isHuman bit, isMalicious bit, botCategory varchar(30), botName varchar(100), claimsFamily varchar(50), ukey_rule int)

	insert into #ua (ukey, userAgent)
	select ukey, ltrim(rtrim(left(isnull(userAgent, ''), 2000)))
		from dm_userAgent (nolock)

	-- every rule each user agent matches
	create table #matches (ukey int, ukey_rule int, ruleAction varchar(20), priority int, category varchar(30), botName varchar(100), claimsFamily varchar(50))

	insert into #matches (ukey, ukey_rule, ruleAction, priority, category, botName, claimsFamily)
	select u.ukey, r.ukey, r.ruleAction, r.priority, r.category, r.botName, r.claimsFamily
		from #ua u
		join dm_userAgentRule r (nolock) on r.isEnabled = 1 and u.userAgent like r.pattern

	create clustered index ix_matches on #matches (ukey, priority desc, ukey_rule)

	-- 1. nothing at all
	update #ua
		set isHuman = 0, isMalicious = 0, botCategory = 'empty', botName = 'No user agent'
		where userAgent in ('', '-')

	-- 2. a person, whatever else matches
	update u
		set isHuman = 1, isMalicious = 0, ukey_rule = m.ukey_rule
		from #ua u
		cross apply (
			select top 1 m.ukey_rule from #matches m
				where m.ukey = u.ukey and m.ruleAction = 'human'
				order by m.priority desc, m.ukey_rule) m
		where u.isHuman is null

	-- 3. a bot, named by the most specific rule
	update u
		set isHuman = 0, isMalicious = 0, botCategory = m.category, botName = m.botName, ukey_rule = m.ukey_rule,
			claimsFamily = (
				select top 1 f.claimsFamily from #matches f
					where f.ukey = u.ukey and f.ruleAction in ('bot', 'malicious', 'allow') and f.claimsFamily is not null
					order by f.priority desc, f.ukey_rule)
		from #ua u
		cross apply (
			select top 1 m.ukey_rule, m.category, m.botName from #matches m
				where m.ukey = u.ukey and m.ruleAction in ('bot', 'malicious', 'allow')
				order by m.priority desc, m.ukey_rule) m
		where u.isHuman is null

	update u
		set isMalicious = 1
		from #ua u
		where u.ukey_rule is not null and u.isHuman = 0 and u.claimsFamily is null
			and exists (select 1 from #matches m where m.ukey = u.ukey and m.ruleAction = 'malicious')
			and not exists (select 1 from #matches m where m.ukey = u.ukey and m.ruleAction = 'allow')

	-- 4. no rule: browsers too old to be real, non-browsers, bare user agents
	-- (desktop browsers update themselves; phones and tablets get more slack)
	update #ua
		set isHuman = 0, isMalicious = 0, botCategory = 'outdated', botName = 'Outdated Chrome'
		where isHuman is null and @nCurrentChrome > 0
			and dbo.fn_userAgentVersion(userAgent, 'Chrome/') < @nCurrentChrome
				- case when userAgent like '%Mobile%' or userAgent like '%Android%' then @nBehindMobile else @nBehind end

	update #ua
		set isHuman = 0, isMalicious = 0, botCategory = 'outdated', botName = 'Outdated Firefox'
		where isHuman is null and @nCurrentFirefox > 0
			and dbo.fn_userAgentVersion(userAgent, 'Firefox/') < @nCurrentFirefox
				- case when userAgent like '%Mobile%' or userAgent like '%Android%' then @nBehindMobile else @nBehind end

	update #ua
		set isHuman = 0, isMalicious = 0, botCategory = 'outdated', botName = 'Outdated Safari'
		where isHuman is null and @nCurrentSafari > 0
			and userAgent like '%Version/%Safari/%' and userAgent not like '%Chrome/%'
			and userAgent not like '%Chromium/%' and userAgent not like '%Android%'
			and userAgent not like '%CriOS/%' and userAgent not like '%FxiOS/%' and userAgent not like '%EdgiOS/%'
			and dbo.fn_userAgentVersion(userAgent, 'Version/') < @nCurrentSafari
				- case when userAgent like '%Mobile%' or userAgent like '%iPhone%' or userAgent like '%iPad%'
					then @nBehindMobile else @nBehindSafari end

	update #ua
		set isHuman = 0, isMalicious = 0, botCategory = 'non-browser'
		where isHuman is null and @bNonBrowser = 1
			and userAgent not like 'Mozilla/%' and userAgent not like 'Opera/%'

	update #ua
		set isHuman = 0, isMalicious = 0, botCategory = 'library', botName = 'Bare user agent'
		where isHuman is null and len(userAgent) < 25

	-- 5. a person
	update #ua
		set isHuman = 1, isMalicious = 0
		where isHuman is null

	-- ********************************************************************************************
	-- Preview: what the apply below would change, most serious first. Nothing is written.
	-- ********************************************************************************************
	if @bPreview = 1
	begin
		select
			case when isnull(d.isMalicious, 0) = 0 and u.isMalicious = 1 then 'newly malicious'
				when d.isMalicious = 1 and u.isMalicious = 0 then 'no longer malicious'
				when isnull(d.isHuman, 1) = 1 and u.isHuman = 0 then 'newly bot'
				else 'back to human' end as change,
			d.ukey, d.userAgent, d.dateAdded,
			u.botCategory, u.botName, u.claimsFamily,
			r.pattern as deciding_rule, r.ruleAction as deciding_action, r.notes as rule_notes,
			(select top 1 mr.pattern
				from #matches m
				join dm_userAgentRule mr (nolock) on mr.ukey = m.ukey_rule
				where m.ukey = u.ukey and m.ruleAction = 'malicious'
				order by m.priority desc, m.ukey_rule) as malicious_rule,
			d.isHuman as isHuman_now, u.isHuman as isHuman_after,
			isnull(d.isMalicious, 0) as isMalicious_now, u.isMalicious as isMalicious_after
			from dm_userAgent d (nolock)
			join #ua u on u.ukey = d.ukey
			left join dm_userAgentRule r (nolock) on r.ukey = u.ukey_rule
			where (isnull(d.isMalicious, 0) = 0 and u.isMalicious = 1)
				or (d.isMalicious = 1 and u.isMalicious = 0)
				or (isnull(d.isHuman, 1) = 1 and u.isHuman = 0)
				or (@bAllowReclassifyToHuman = 1 and d.isHuman = 0 and u.isHuman = 1)
			order by
				case when isnull(d.isMalicious, 0) = 0 and u.isMalicious = 1 then 1
					when d.isMalicious = 1 and u.isMalicious = 0 then 2
					when isnull(d.isHuman, 1) = 1 and u.isHuman = 0 then 3 else 4 end,
				u.botCategory, u.botName, d.userAgent

		print 'Preview only, nothing changed. Chrome ' + convert(varchar(10), @nCurrentChrome)
			+ ', Firefox ' + convert(varchar(10), @nCurrentFirefox)
			+ ', Safari ' + convert(varchar(10), isnull(@nCurrentSafari, 0)) + ' would be the current versions.'
		return
	end

	-- ********************************************************************************************
	-- Apply
	-- ********************************************************************************************
	update d
		set botCategory = u.botCategory, botName = u.botName, claimsFamily = u.claimsFamily,
			ukey_rule = u.ukey_rule, classifiedDate = @dNow
		from dm_userAgent d
		join #ua u on u.ukey = d.ukey
		where isnull(d.botCategory, '') <> isnull(u.botCategory, '')
			or isnull(d.botName, '') <> isnull(u.botName, '')
			or isnull(d.claimsFamily, '') <> isnull(u.claimsFamily, '')
			or isnull(d.ukey_rule, -1) <> isnull(u.ukey_rule, -1)
			or d.classifiedDate is null

	-- newly identified bots
	update d
		set isHuman = 0
		from dm_userAgent d
		join #ua u on u.ukey = d.ukey
		where isnull(d.isHuman, 1) = 1 and u.isHuman = 0
	set @nNewBots = @@rowcount

	update d
		set isMalicious = 1
		from dm_userAgent d
		join #ua u on u.ukey = d.ukey
		where isnull(d.isMalicious, 0) = 0 and u.isMalicious = 1
	set @nNewMalicious = @@rowcount

	-- no longer malicious under the current rules
	update d
		set isMalicious = 0
		from dm_userAgent d
		join #ua u on u.ukey = d.ukey
		where d.isMalicious = 1 and u.isMalicious = 0
	set @nNoLongerMalicious = @@rowcount

	if @bAllowReclassifyToHuman = 1
	begin
		update d
			set isHuman = 1
			from dm_userAgent d
			join #ua u on u.ukey = d.ukey
			where d.isHuman = 0 and u.isHuman = 1
		set @nNewHumans = @@rowcount
	end

	print convert(varchar(20), @nNewBots) + ' user agents newly identified as bots, '
		+ convert(varchar(20), @nNewMalicious) + ' newly malicious, '
		+ convert(varchar(20), @nNoLongerMalicious) + ' no longer malicious, '
		+ convert(varchar(20), @nNewHumans) + ' moved back to human. Chrome '
		+ convert(varchar(10), @nCurrentChrome) + ', Firefox ' + convert(varchar(10), @nCurrentFirefox) + '.'
end
GO
IF OBJECT_ID(N'dbo.pr_botDetection_seed') IS NOT NULL DROP PROCEDURE [dbo].[pr_botDetection_seed]
GO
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
		-- SQL injection in the user agent (also caught by pr_maintainIPBlockList)
		('''%', 'malicious', 'scanner', 'SQL injection in the user agent', NULL, 95, 'Starts with a quote'),
		('%[+ ]union[+ ]%select%', 'malicious', 'scanner', 'SQL injection in the user agent', NULL, 95, 'UNION ... SELECT'),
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
IF OBJECT_ID(N'dbo.pr_clientIP_classify') IS NOT NULL DROP PROCEDURE [dbo].[pr_clientIP_classify]
GO
-- ================================================================================================
-- Weblogs.dbo.pr_clientIP_classify
--
-- Works out what kind of network each client address is on, and maintains its not-human flag
-- (dm_clientIP.isBlocked) accordingly. Run daily by the "Monitor - Weblogs - Bot Detection" job,
-- after pr_ipLists_refresh.
--
-- Classifies addresses never classified, then those classified more than 'Bot Detection -
-- Reclassify IP After Days' ago, up to @nBatchSize a run. networkType, first match wins:
--   private, allow   on the 'Private and reserved' or 'Allow list' lists
--   bot              on a verified bot's published list (search, ai, fetcher, monitoring);
--                    ipListFamily names the operator
--   privacy-relay    iCloud Private Relay, or a relay network in dm_asnType
--   datacenter       a cloud or hosting provider's published ranges, or a hosting network
--   residential, mobile, business
--                    the announcing network's kind, from dm_asnType, else dm_asnKeyword
--   unknown          none of the above
--
-- Then, across all addresses:
--   - Never blocked: private, allow-listed and verified-bot addresses.
--   - Datacenter addresses are not human (blockReason 'datacenter'), unless 'Bot Detection -
--     Datacenter IPs Are Not Human' is 0. They stay that way while they are datacenter.
--   - Residential, mobile and privacy-relay addresses are unblocked once they have been clean
--     for 'Bot Detection - Unblock Residential After Days' (default 30): these addresses are
--     reassigned to new people. Datacenter, business and unknown addresses stay blocked.
--
-- The first run on an existing installation has every address to classify; run it by hand with
-- a larger batch, or let the daily job work through them.
--
-- With @bNewOnly = 1, only classifies addresses never classified, and marks just those that are
-- datacenter addresses; the passes over every address wait for the daily run. pr_importWeblogs
-- calls it this way after adding new addresses, so the day's reports see them classified.
--
-- exec pr_clientIP_classify
-- exec pr_clientIP_classify @nBatchSize = 50000, @bNewOnly = 1
-- exec pr_clientIP_classify @nBatchSize = 2000000
-- select networkType, isBlocked, blockReason, count(*) from dm_clientIP group by networkType, isBlocked, blockReason order by 1, 2, 3
-- ================================================================================================
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE procedure [dbo].[pr_clientIP_classify] (@nBatchSize int = 250000, @bNewOnly bit = 0)
as
begin
	set nocount on
	declare @dNow datetime = getdate()
	declare @nRecheckDays int = dbo.fn_botSetting('Bot Detection - Reclassify IP After Days', 7)
	declare @nUnblockDays int = dbo.fn_botSetting('Bot Detection - Unblock Residential After Days', 30)
	declare @bDatacenter bit = case when dbo.fn_botSetting('Bot Detection - Datacenter IPs Are Not Human', 1) = 1 then 1 else 0 end
	declare @nClassified int, @nUnblocked int, @nDatacenter int, @nVerified int

	-- ********************************************************************************************
	-- Classify a batch: new addresses first, then the longest unchecked
	-- ********************************************************************************************
	create table #ips (ukey int primary key, ipBinary binary(16) null)

	insert into #ips (ukey, ipBinary)
	select top (@nBatchSize) ukey, isnull(ipBinary, dbo.fn_ipToBinary(clientIP))
		from dm_clientIP (nolock)
		where classifiedDate is null
			or (@bNewOnly = 0 and classifiedDate < dateadd(day, -@nRecheckDays, @dNow))
		order by case when classifiedDate is null then 0 else 1 end, classifiedDate, ukey

	create table #class (
		ukey int primary key, ipBinary binary(16) null,
		listName varchar(100) null, category varchar(30) null, listFamily varchar(50) null,
		asn int null, asnDescription varchar(400) null, asnType varchar(20) null, keywordType varchar(20) null)

	insert into #class (ukey, ipBinary, listName, category, listFamily, asn, asnDescription)
	select i.ukey, i.ipBinary, l.listName, l.category, l.listFamily,
			case when a.rangeEnd >= i.ipBinary then a.asn end,
			case when a.rangeEnd >= i.ipBinary then a.asnDescription end
		from #ips i
		-- the first list holding the address
		outer apply (
			select top 1 s.listName, s.category, s.listFamily
				from dm_ipListSource s (nolock)
				cross apply (
					select top 1 m.rangeEnd
						from dm_ipListRangeMerged m (nolock)
						where m.ukey_source = s.ukey
							and m.rangeStart <= i.ipBinary
						order by m.rangeStart desc
					) m
				where s.isEnabled = 1 and s.category <> 'asn' and m.rangeEnd >= i.ipBinary
				order by s.matchOrder, s.ukey
			) l
		-- the network announcing it
		outer apply (
			select top 1 r.rangeEnd, r.asn, r.asnDescription
				from dm_asnRange r (nolock)
				where r.rangeStart <= i.ipBinary
				order by r.rangeStart desc
			) a

	update c
		set asnType = t.networkType
		from #class c
		join dm_asnType t (nolock) on t.asn = c.asn

	update c
		set keywordType = (
			select top 1 k.networkType
				from dm_asnKeyword k (nolock)
				where c.asnDescription like '%' + k.keyword + '%'
				order by k.priority desc, len(k.keyword) desc)
		from #class c
		where c.asnType is null and c.asnDescription is not null

	update d
		set ipBinary = c.ipBinary,
			networkType = case
				when c.ipBinary is null then 'unknown'
				when c.category in ('private', 'allow') then c.category
				when c.category in ('search', 'ai', 'fetcher', 'monitoring') then 'bot'
				when c.category in ('privacy-relay', 'datacenter') then c.category
				when c.asnType is not null then c.asnType
				when c.keywordType is not null then c.keywordType
				else 'unknown' end,
			networkName = left(coalesce(c.listName, c.asnDescription), 400),
			ipListFamily = case when c.category in ('search', 'ai', 'fetcher', 'monitoring') then c.listFamily end,
			asn = c.asn,
			classifiedDate = @dNow
		from dm_clientIP d
		join #class c on c.ukey = d.ukey
	set @nClassified = @@rowcount

	-- ********************************************************************************************
	-- Not-human flags
	-- ********************************************************************************************

	-- new addresses only: mark the datacenter ones and stop; the passes below are for the daily run
	if @bNewOnly = 1
	begin
		if @bDatacenter = 1
			update d
				set isBlocked = 1, blockReason = 'datacenter', blockedDate = @dNow
				from dm_clientIP d
				join #ips i on i.ukey = d.ukey
				where isnull(d.isBlocked, 0) = 0 and d.networkType = 'datacenter'
		set @nDatacenter = case when @bDatacenter = 1 then @@rowcount else 0 end

		print convert(varchar(20), @nClassified) + ' new addresses classified; '
			+ convert(varchar(20), @nDatacenter) + ' datacenter addresses marked not human.'
		return
	end

	-- never blocked: private, allow-listed and verified-bot addresses (bots are already not
	-- human by their user agent; blocking would also feed them to the firewall block list)
	update dm_clientIP
		set isBlocked = 0, unblockedDate = @dNow, blockReason = NULL
		where isBlocked = 1 and networkType in ('private', 'allow', 'bot')
	set @nVerified = @@rowcount

	-- datacenter addresses are not human
	if @bDatacenter = 1
		update dm_clientIP
			set isBlocked = 1, blockReason = 'datacenter', blockedDate = @dNow
			where isnull(isBlocked, 0) = 0 and networkType = 'datacenter'
	set @nDatacenter = case when @bDatacenter = 1 then @@rowcount else 0 end

	-- ...until they aren't (moved off a cloud list, or the setting turned off)
	update dm_clientIP
		set isBlocked = 0, unblockedDate = @dNow, blockReason = NULL
		where isBlocked = 1 and blockReason = 'datacenter'
			and (networkType <> 'datacenter' or @bDatacenter = 0)

	-- residential, mobile and relay addresses go to new people: unblock once clean long enough
	update dm_clientIP
		set isBlocked = 0, unblockedDate = @dNow, blockReason = NULL
		where isBlocked = 1
			and networkType in ('residential', 'mobile', 'privacy-relay')
			and isnull(lastBadDate, isnull(blockedDate, dateAdded)) < dateadd(day, -@nUnblockDays, @dNow)
	set @nUnblocked = @@rowcount

	print convert(varchar(20), @nClassified) + ' addresses classified; '
		+ convert(varchar(20), @nDatacenter) + ' datacenter addresses newly marked not human; '
		+ convert(varchar(20), @nUnblocked) + ' residential/mobile addresses unblocked after '
		+ convert(varchar(10), @nUnblockDays) + ' clean days; '
		+ convert(varchar(20), @nVerified) + ' verified bot or allow-listed addresses unblocked.'
end
GO
IF OBJECT_ID(N'dbo.pr_importWeblogs') IS NOT NULL DROP PROCEDURE [dbo].[pr_importWeblogs]
GO
/****** Object:  StoredProcedure [dbo].[pr_importWeblogs]    Script Date: 12/17/2026 9:01:13 AM ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
-- select * from dm_sources where sourcePath like '%w3svc34%' order by ukey desc
-- select * from dm_sourceFiles where sourceFile like '%u_ex240628%'
-- select top 100 * from dm_sourceFiles order by ukey desc
-- select top 100 * from fact_weblogs_stage_hist
--
-- truncate table fact_weblogs_stage_hist
-- exec pr_importWeblogs 1, 64
-- select * from fact_weblogs_stage_hist order by ukey

CREATE procedure [dbo].[pr_importWeblogs] (@nUkeySource int, @nUkeySourceFile int = null)
as
begin
	set nocount on

	declare @cWeblogPath varchar(500)
	declare @bReadHeader bit
	declare @bisIIS bit
	declare @bisApache bit
	declare @nMonthsBackToLook int
	declare @cSQLCommand varchar(2000)
	declare @cWebserver varchar(500)
	declare @nFieldCounter int

	declare @cTimestamp varchar(50) =
		convert(varchar(20), @nUkeySource) + '_' +
		right('0000' + convert(varchar(20), datepart(year, getDate())), 4) +
		right('00' + convert(varchar(20), datepart(month, getDate())), 2) +
		right('00' + convert(varchar(20), datepart(day, getDate())), 2) +
		right('00' + convert(varchar(20), datepart(hour, getDate())), 2) +
		right('00' + convert(varchar(20), datepart(minute, getDate())), 2) +
		right('00' + convert(varchar(20), datepart(second, getDate())), 2) +
		right('00' + convert(varchar(20), datepart(MILLISECOND, getDate())), 3)

	declare @cFormatFile varchar(500) = 'c:\temp\import_' + @cTimestamp + '.fmt'

	select
		@cWeblogPath = sourcePath,
		@bReadHeader = readHeader,
		@bisIIS = isIIS,
		@bisApache = isApache,
		@nMonthsBackToLook = monthsBackToLook,
		@cWebserver = left(replace(sourcePath, '\\', ''), charindex('\', replace(sourcePath, '\\', '')) - 1)
		from dm_sources (nolock)
		where ukey = @nUkeySource

	if @cWebserver in ('c:')
		set @cWebserver = @@servername

	--**********************************************************

	if right(@cWeblogPath, 1) <> '\'
		set @cWeblogPath = @cWeblogPath + '\'

	--**********************************************************

	declare @cSQLString nvarchar(4000)
	declare @cDirectory varchar(500)
	declare @cThisFile varchar(1000)
	declare @cModifiedFile varchar(1000)
	declare @nUkeySite int
	declare @dFileDate dateTime
	declare @nFileSize bigint
	declare @cFieldList varchar(8000)
	declare @nCounter int
	declare @cFieldName varchar(200)
	declare @cTableField varchar(200)
	declare @cServerName varchar(200)
	declare @cThisSubject varchar(200)
	declare @cThisMessage varchar(8000)
	declare @dMinYMD dateTime
	declare @dMaxYMD dateTime
	declare @bDeleteFile bit
	declare @nRowsLoaded bigint
	declare @bHasXForwardedFor bit

	set @cServerName = convert(varchar(200), serverProperty('servername'))

	create table #filesToImport (ukey int identity, dirString varchar(500), fileName varchar(500), directory varchar(500),
		filePath varchar(500), fileDate dateTime, fileSize bigint)
	create table #results (wideString varchar(8000))

	create clustered index ix_tmp_filesToImport_ukey on #filesToImport (ukey) with fillfactor = 80

	-- ***********************************************************************************************************************************
	-- ***********************************************************************************************************************************

	set @cSQLString = 'select top 0 * into ##weblogs_stage_' + @cTimestamp + ' from fact_weblogs_stage (nolock)'
	insert into #results
	exec sp_executeSQL @cSQLString

	set @cSQLString = 'select top 0 * into ##weblogs_preview_' + @cTimestamp + ' from fact_weblogs_preview (nolock)'
	insert into #results
	exec sp_executeSQL @cSQLString

	set @cSQLString = 'create table ##formatfile_' + @cTimestamp + ' (ukey int, formatString varchar(1000))'
	insert into #results
	exec sp_executeSQL @cSQLString

	if object_id('tempdb..#weblog_preview') is not null
		drop table #weblog_preview

	select top 0 * into #weblog_preview from fact_weblogs_preview

	create table #formatfile (ukey int, formatString varchar(1000))

	select top 0 * into #fact_weblogs_stage from fact_weblogs_stage

	-- ***********************************************************************************************************************************
	-- ***********************************************************************************************************************************

	if @bisIIS = 1
		set @cSQLString = 'dir "' + @cWeblogPath + '*.log" /s'

	if @bisApache = 1
		set @cSQLString = 'dir "' + @cWeblogPath + '*log*" /s'

	print @cSQLString

	insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('Taking directory of ' + @cWeblogPath, @nUkeySource, @cWebserver)

	insert into #filesToImport (dirString)
	exec master..xp_cmdshell @cSQLString

	insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('Found ' + convert(varchar(20), @@rowcount) + ' files to import', @nUkeySource, @cWebserver)

--select * from #filesToImport

	if @@error <> 0 or (select count(*) from #filesToImport where dirString like '%access%denied%' or dirString like '%logon failure%' or dirString like '%The user name or password is incorrect%') > 0
	begin
		set @cThisSubject = 'Unable to read from ' + @cWeblogPath + '.'
		set @cThisMessage = 'Received Access is denied reading ' + @cWeblogPath + '.'

		select @cThisMessage = @cThisMessage + char(13) + isnull(dirString, '')
			from #filesToImport

		print @cThisMessage

		insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values (left(@cThisMessage, 10000), @nUkeySource, @cWebserver)

		insert into notification..notificationLog_stage (servername, severity, subject, message) values (@cWeblogPath, 2, @cThisSubject, @cThisMessage)

		update dm_sources set isEnabled = 0 where ukey = @nUkeySource
	end

	--insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('Updating information on found files')

	set @cDirectory = ''

	update #filesToImport
		set @cDirectory = directory = case
			when dirString like '%directory of%' then substring(dirString, charindex('\', dirString), 500)
			else @cDirectory end,
			fileDate = case when isDate(left(dirString, 22)) = 1 then convert(dateTime, left(dirString, 22)) else null end,
			fileSize = case when dirString like '%.log%' or dirString like '%_log%'
				then dbo.fn_returnDigits(left(ltrim(substring(dirString, 22, 99)), charindex(' ', ltrim(substring(dirString, 22, 99)))), 0) else 0 end,
			fileName = case when dirString like '%.log%' or dirString like '%_log%'
				then rtrim(ltrim(right(rtrim(ltrim(dirString)), charindex(' ', reverse(rtrim(ltrim(dirString)))))))
				else null end
		from #filesToImport

	delete from #filesToImport where right(fileName, 3) = '.gz' or fileName in ('suexec_log', 'modsec_debug.log', 'error_log')

	update #filesToImport
		set filePath = directory + '\' + fileName

--select * from #filesToImport

	delete from #filesToImport where isnull(fileName, '') = '' or isnull(directory, '') = ''

	-- if they're still being written and the file is on a network share (read: locked), don't bother
	--delete from #filesToImport where dateDiff(minute, fileDate, getDate()) < 10 and charindex('\\', filePath) > 0 and @bIsApache = 0

	-- get rid of anything we've already added
	if isnull(@nUkeySourceFile, 0) <> 0
	begin
		delete a
			from #filesToImport a
			left outer join dm_sourceFiles b on a.filePath = b.sourceFile
			where not isnull(b.ukey, 0) = @nUkeySourceFile

		print 'deleted ' + convert(varchar(20), @@rowcount) + ' rows'
	end

	delete #filesToImport
		from #filesToImport a
		join dm_sourceFiles b on a.filePath = b.sourceFile
			and a.fileSize = b.fileSize
		where (isnull(@nUkeySourceFile, 0) = 0 or not b.ukey = @nUkeySourceFile)
			and b.rowsLoaded is not null	-- if the file was seen but the import failed, the rowsLoaded will be NULL
--			and a.fileDate = b.fileDate

	-- don't bother importing any file we've already failed on twice
	delete #filesToImport
		from #filesToImport a
		join dm_sourceFiles b on a.filePath = b.sourceFile
			and b.errors >= 10

	-- get rid of anything more than six months old
	delete from #filesToImport
		where fileDate < dateAdd(month, -@nMonthsBackToLook, getDate())

	---- get rid of anything tiny
	--delete from #filesToImport
	--	where fileSize < 10000

	---- temporary rule!!
	--delete from #filesToImport where filePath like '%ex071124.log' or filePath like '%ex071123.log'
	--delete from #filesToImport where filePath like '%.log%' and right(filePath, 4) <> '.log'

	-- delete any file from the current day and hour
	--delete from #filesToImport where convert(varchar(10), fileDate, 120) = convert(varchar(10), getDate(), 120) and datepart(hour, fileDate) = datepart(hour, getDate())

	-- we really don't want to pull in more than 75 files at a time
	delete from #filesToImport
		where fileDate < (
			select top 1 fileDate
				from (
					select top 75 fileDate
						from #filesToImport
--						where fileDate > dateAdd(month, -@nMonthsBackToLook, getDate())
						order by fileDate desc
					) a
				order by fileDate
			)

	set @cThisFile = (select max(filePath) + 'Z' from #filesToImport)

	insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('Found ' + convert(varchar(20), (select count(*) from #filesToImport)) + ' valid new files to import', @nUkeySource, @cWebserver)

	while exists (select top 1 filePath from #filesToImport where filePath < @cThisFile)
	begin
		select top 1
			@cThisFile = filePath,
			@dFileDate = isnull(fileDate, getDate()),
			@nFileSize = isnull(fileSize, 0)
			from #filesToImport
			where filePath < @cThisFile
			order by filePath desc

		set @cModifiedFile = @cThisFile
		set @bDeleteFile = 0

		print replicate('*', 100)
		print 'File Name: ' + @cModifiedFile
		print 'File Date: ' + convert(varchar(20), @dFileDate)
		print 'File Size: ' + convert(varchar(20), @nFileSize)

		--insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('File Name: ' + @cModifiedFile)
		--insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('File Date: ' + convert(varchar(20), @dFileDate, 120))
		--insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('File Size: ' + convert(varchar(20), @nFileSize))

		insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('Inserting from ' + @cModifiedFile, @nUkeySource, @cWebserver)

		if @bReadHeader = 1
		begin

			--*********************************************************************************************************
			-- we try and read in a couple rows to validate that the file is not locked
			--*********************************************************************************************************

			set @cSQLString = 'truncate table ##weblogs_preview_' + @cTimestamp
			insert into #results
			exec sp_executeSQL @cSQLString

			--truncate table fact_weblogs_preview

			set @cSQLString = '
				bulk insert ##weblogs_preview_' + @cTimestamp + '
					from ''' + @cModifiedFile + '''
					WITH
					(
						FIRSTROW = 1,
						LASTROW = 10,
						ROWTERMINATOR =''\n'',
						MAXERRORS = 1000
					)'

			truncate table #results

			begin try
				print 'Loading preview of ' + @cModifiedFile
				print @cSQLString

				insert into #results (wideString)
				exec sp_executeSQL @cSQLString

				truncate table #weblog_preview

				set @cSQLString = 'select * from ##weblogs_preview_' + @cTimestamp

				insert into #weblog_preview
				exec sp_executeSQL @cSQLString
			end try
			begin catch
				if @@error <> 0 or (select count(*) from #results where wideString like '%error%') > 0
				begin
					if (error_message() like '%being used by another process%' or error_message() like '%could not be opened%')
						and not error_message() like '%access%denied%'
					begin
						-- here there's a good chance the file is locked
						-- and i'd like to copy it to a new file name and see if it'll open then

						set @cSQLString = 'copy "' + @cModifiedFile + '" "' + @cModifiedFile + '_' + @cTimeStamp + '"'
						exec master..xp_cmdShell @cSQLString

						set @cModifiedFile = @cModifiedFile + '_' + @cTimeStamp

						set @cSQLString = '
							bulk insert ##weblogs_preview_' + @cTimestamp + '
								from ''' + @cModifiedFile + '''
								WITH
								(
									FIRSTROW = 2,
									LASTROW = 10,
									ROWTERMINATOR =''\n'',
									MAXERRORS = 1000
								)'

						insert into #results (wideString)
						exec sp_executeSQL @cSQLString

						set @bDeleteFile = 1

						truncate table #weblog_preview

						set @cSQLString = 'select * from ##weblogs_preview_' + @cTimestamp

						insert into #weblog_preview
						exec sp_executeSQL @cSQLString
					end
					else
					begin
						set @cThisSubject = 'Unable to read from ' + @cModifiedFile + '.'
						set @cThisMessage = 'Received error reading preview ' + @cModifiedFile + '. ' + char(13) + char(13) + isnull(ERROR_MESSAGE(), 'N/A') + char(13) + char(13) + isnull(@cSQLString, 'NULL SQL STRING')

						select @cThisMessage = @cThisMessage + char(13) + isnull(wideString, '')
							from #results

						--print @cThisMessage

						insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values (left(@cThisMessage, 10000), @nUkeySource, @cWebserver)

						if @cThisMessage not like '%being used by another process%'
							if exists (select [name] from master..sysdatabases where [name] = 'notification')
								insert into notification..notificationLog_stage (servername, severity, subject, message) values (@cWeblogPath, 2, @cThisSubject, @cThisMessage)

						continue
					end
				end
			end catch

			insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('Done loading preview of ' + @cModifiedFile, @nUkeySource, @cWebserver)

			truncate table #formatfile

			--*********************************************************************************************************
			-- we check the header rows, if specified, for format information
			--*********************************************************************************************************


--if suser_sname() in ('sa')
--	select * from fact_weblogs_preview

			set @cFieldList = (select top 1 wideString from #weblog_preview where left(widestring, 8) = '#Fields:')
			print 'Field list: ' + @cFieldList
			insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('Fieldlist:' + @cFieldList, @nUkeySource, @cWebserver)

			set @nCounter = 2
			set @cFieldName = 'nothing'
			set @cTableField = ''

			insert into #formatfile (ukey, formatString)
			select 1, '8.0'
			union
			select 2, '19'
			union
			select 99 as ukey, --b.colID + 2,
					'' + 															-- source field number here
					char(9) + 'SQLCHAR' +											-- source data type
					char(9) + '0' +													-- source prefix length
					char(9) + convert(varchar(20), b.length) +						-- source data length
					char(9) + '" "' +												-- source terminator
					char(9) + convert(varchar(20), b.colID) +						-- server column number
					char(9) + b.[name] collate SQL_Latin1_General_CP1_CI_AS +		-- server field name
					char(9) + isnull(b.collation, 'SQL_Latin1_General_CP1_CI_AS') collate SQL_Latin1_General_CP1_CI_AS
				from sysobjects a
				join syscolumns b on a.id = b.id
				where a.[name] = 'fact_weblogs_stage'

			--insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('Format file header generated')

			if @cFieldList like '%x-forwarded-for%'
			begin
				set @bHasXForwardedFor = 1
			end
			else
			begin
				set @bHasXForwardedFor = 0
			end

			while isnull(@cFieldName, '') <> ''
			begin
				set @cFieldName = (select dbo.fn_returnListItem(@cFieldList, @nCounter, ' '))

				if @bIsIIS = 1
				begin
					-- date time s-sitename s-computername s-ip cs-method cs-uri-stem cs-uri-query s-port cs-username c-ip cs-version
					-- cs(User-Agent) cs(Cookie) cs(Referer) cs-host sc-status sc-substatus sc-win32-status sc-bytes cs-bytes time-taken

					-- date time s-computername s-ip cs-method cs-uri-stem cs-uri-query s-port cs-username c-ip cs(User-Agent) cs(Cookie)
					-- cs(Referer) cs-host sc-status sc-substatus sc-win32-status sc-bytes cs-bytes time-taken
					set @cTableField = case
						when @cFieldName = 'date' then 'date'
						when @cFieldName = 'time' then 'time'
						when @cFieldName = 's-computername' then 'computerName'
						when @cFieldName = 's-ip' then 'sourceIP'
						when @cFieldName = 'cs-method' then 'method'
						when @cFieldName = 'cs-uri-stem' then 'uriStem'
						when @cFieldName = 'cs-uri-query' then 'queryString'
						when @cFieldName = 's-port' then 'sourcePort'
						when @cFieldName = 'cs-username' then 'userName'
						when @cFieldName = 'c-ip' then 'clientIP'
						when @cFieldName = 'cs(User-Agent)' then 'userAgent'
						when @cFieldName = 'cs(Referer)' then 'referer'
						when @cFieldName = 'sc-status' then 'requestStatus'
						when @cFieldName = 'sc-substatus' then 'requestSubStatus'
						when @cFieldName = 'sc-win32-status' then 'win32Status'
						when @cFieldName = 'sc-bytes' then 'bytes'
						when @cFieldName = 'cs-bytes' then 'clientbytes'
						when @cFieldName = 'time-taken' then 'timeTaken'
						when @cFieldName = 's-sitename' then 'siteName'
						when @cFieldName = 'cs(Cookie)' then 'cookie'
						when @cFieldName = 'cs-host' then 'hostName'
						when @cFieldName = 'cs-version' then 'version'
						when @cFieldName = 'x-forwarded-for' then 'xForwardedFor'
						else ''
						end
				end

				if @cTableField <> ''
				begin
--					print 'Processing log field ' + @cFieldName + ' into ' + @cTableField

					update #formatfile
						set formatString = convert(varchar(20), @nCounter - 1) + formatString, -- prefix with the source file field number
							ukey = @nCounter + 1
						where formatString like '%' + char(9) + @cTableField + char(9) + '%'
				end
				set @nCounter = @nCounter + 1
			end

			--insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('Format file detail generated with ' + convert(varchar(20), @nCounter) + ' fields')

		end
		else
		begin
			-- here we're not reading a header from the import file

			if @bisApache = 1
			begin
				insert into #formatfile (ukey, formatString)
				select 1, '8.0'
				union
				select 2, '19'
				union
				select 3, '1' + char(9) + 'SQLCHAR' + char(9) + '0' + char(9) + '100' + char(9) + '" "' + char(9) + '3' + char(9) + 'sourceIP' + char(9) + 'SQL_Latin1_General_CP1_CI_AS'
				union
				select 4, '2' + char(9) + 'SQLCHAR' + char(9) + '0' + char(9) + '5' + char(9) + '" "' + char(9) + '0' + char(9) + 'date' + char(9) + 'SQL_Latin1_General_CP1_CI_AS'
				union
				select 5, '3' + char(9) + 'SQLCHAR' + char(9) + '0' + char(9) + '50' + char(9) + '" ["' + char(9) + '8' + char(9) + 'username' + char(9) + 'SQL_Latin1_General_CP1_CI_AS'
				union
				select 7, '4' + char(9) + 'SQLCHAR' + char(9) + '0' + char(9) + '50' + char(9) + '"] "' + char(9) + '20' + char(9) + 'timeString' + char(9) + 'SQL_Latin1_General_CP1_CI_AS'
				union
				select 10, '5' + char(9) + 'SQLCHAR' + char(9) + '0' + char(9) + '4000' + char(9) + '"\" "' + char(9) + '21' + char(9) + 'requestString' + char(9) + 'SQL_Latin1_General_CP1_CI_AS'
				union
				select 12, '6' + char(9) + 'SQLCHAR' + char(9) + '0' + char(9) + '20' + char(9) + '" "' + char(9) + '11' + char(9) + 'requestStatus' + char(9) + 'SQL_Latin1_General_CP1_CI_AS'
				union
				select 13, '7' + char(9) + 'SQLCHAR' + char(9) + '0' + char(9) + '20' + char(9) + '" "' + char(9) + '17' + char(9) + 'bytes' + char(9) + 'SQL_Latin1_General_CP1_CI_AS'
			end
		end

-- select top 100 * from fact_weblogs_stage

		if @bisApache = 1
			and @cThisFile like '%modsec_audit%'
		begin
			set @cSQLString = 'truncate table fact_weblogs_preview'
			insert into #results
			exec sp_executeSQL @cSQLString

			set @cSQLString = '
				bulk insert fact_weblogs_preview
					from ''' + @cThisFile + '''
					WITH
					(
						FIELDTERMINATOR ='' '',
						ROWTERMINATOR =''0x0A'',
						MAXERRORS = 1000
					)'

			exec sp_executeSQL @cSQLString

			set @nRowsLoaded = @@ROWCOUNT

			insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('Rows loaded from ' + @cThisFile + ' (' + convert(varchar(20), @nRowsLoaded) + ')', @nUkeySource, @cWebserver)

			update fact_weblogs_preview set wideString = replace(replace(replace(replace(wideString, '[', '"'), ']', '"'), '"GET ', 'GET "'), '"POST ', 'POST "')
			update fact_weblogs_preview set wideString = replace(widestring, ' HTTP/1.1"', '" HTTP/1.1')

			if object_id('tempdb..#modeseclog') is not null
				drop table #modseclog

			create table #modseclog (
				widestring varchar(max),
				ukey int identity,
				field1 varchar(max),
				field2 varchar(max),
				field3 varchar(max),
				field4 varchar(max),
				field5 varchar(max),
				field6 varchar(max),
				field7 varchar(max),
				field8 varchar(max),
				field9 varchar(max),
				field10 varchar(max),
				field11 varchar(max),
				field12 varchar(max),
				field13 varchar(max),
				field14 varchar(max),
				field15 varchar(max),
				field16 varchar(max),
				field17 varchar(max)
				)

			create clustered index ix_modseclog_ukey on #modseclog (ukey) with fillfactor = 60

			insert into #modseclog (widestring)
			select * from fact_weblogs_preview

			set @nRowsLoaded = @@ROWCOUNT

			insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('Ready to loop', @nUkeySource, @cWebserver)

			set @nCounter = 0

			while @nCounter <= @nRowsLoaded
			begin
				update #modseclog
					set field1 = dbo.fn_returnListItem(wideString, 1, ' '),
						field2 = dbo.fn_returnListItem(wideString, 2, ' '),
						field3 = dbo.fn_returnListItem(wideString, 3, ' '),
						field4 = dbo.fn_returnListItem(wideString, 4, ' '),
						field5 = dbo.fn_returnListItem(wideString, 5, ' '),
						field6 = dbo.fn_returnListItem(wideString, 6, ' '),
						field7 = dbo.fn_returnListItem(wideString, 7, ' '),
						field8 = dbo.fn_returnListItem(wideString, 8, ' '),
						field9 = dbo.fn_returnListItem(wideString, 9, ' '),
						field10 = dbo.fn_returnListItem(wideString, 10, ' '),
						field11 = dbo.fn_returnListItem(wideString, 11, ' '),
						field12 = dbo.fn_returnListItem(wideString, 12, ' '),
						field13 = dbo.fn_returnListItem(wideString, 13, ' '),
						field14 = dbo.fn_returnListItem(wideString, 14, ' '),
						field15 = dbo.fn_returnListItem(wideString, 15, ' '),
						field16 = dbo.fn_returnListItem(wideString, 16, ' '),
						field17 = dbo.fn_returnListItem(wideString, 17, ' ')
					where ukey >= @nCounter and ukey < @nCounter + 10000


				--set @nFieldCounter = 1

				--while @nFieldCounter <= 17
				--begin
				--	set @cSQLString = 'update #modseclog set field' + convert(varchar(20), @nFieldCounter) + ' = dbo.fn_returnListItem(wideString, ' + convert(varchar(20), @nFieldCounter) + ', '' '') where ukey >= ' + convert(varchar(20), @nCounter) + ' and ukey < ' + convert(varchar(20), @nCounter + 10000)
				--	exec sp_executeSQL @cSQLString

				--	set @nFieldCounter = @nFieldCounter + 1
				--end

				insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('Fields updated between ' + convert(varchar(20), @nCounter) + ' and ' + convert(varchar(20), @nCounter + 10000-1), @nUkeySource, @cWebserver)

				set @nCounter = @nCounter + 10000
			end

			truncate table #fact_weblogs_stage

			begin try

				insert into #fact_weblogs_stage (method, userName, clientIP, userAgent, requestStatus,
					requestSubstatus, win32Status, hostname, referer, timeString, requestString, version)
				select

					left(field5, 20) as method,
					left(field3, 100) as userName,
					left(field2, 50) as clientIP,
					left(replace(replace(field11, '"', ''), '**', ' '), 1000) as userAgent,
					left(field8, 500) as requestStatus,
					left(field9, 100) as requestSubstatus,
					left(field7, 500) as protocol, --win32status
					left(field1, 500) as hostname,
					left(field10, 1000) as referer,
					left(replace(replace(field4, '"', ''), '**', ' '), 100) as ymd,
					left(replace(replace(field6, '"', ''), '**', ' ') , 4000),
					left(field12, 100) as version
					from #modseclog

				insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('#fact_weblogs_stage populated (' + convert(varchar(20), @@rowcount) + ') from #modseclog', @nUkeySource, @cWebserver)

			end try
			begin catch

				insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('error populating #fact_weblogs_stage from #modseclog: ' + error_message(), @nUkeySource, @cWebserver)

			end catch
		end
		else
		if @bisApache = 1
			and right(@cThisFile, 4) = '_log'
		begin

			set @cSQLString = 'truncate table fact_weblogs_preview'
			insert into #results
			exec sp_executeSQL @cSQLString

			set @cSQLString = '
				bulk insert fact_weblogs_preview
					from ''' + @cThisFile + '''
					WITH
					(
						FIELDTERMINATOR ='' '',
						ROWTERMINATOR =''0x0A'',
						MAXERRORS = 1000
					)'

			exec sp_executeSQL @cSQLString

			set @nRowsLoaded = @@ROWCOUNT

			insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('Rows loaded from ' + @cThisFile + ' (' + convert(varchar(20), @nRowsLoaded) + ')', @nUkeySource, @cWebserver)

			update fact_weblogs_preview set wideString = replace(replace(replace(replace(replace(wideString, '[', '"'), ']', '"'), '"GET ', 'GET "'), '"POST ', 'POST "'), 'HTTP/1.1"', '" HTTP/1.1')

			if object_id('tempdb..#apachelog') is not null
				drop table #apachelog

			create table #apachelog (
				widestring varchar(max),
				ukey int identity,
				field1 varchar(max),
				field2 varchar(max),
				field3 varchar(max),
				field4 varchar(max),
				field5 varchar(max),
				field6 varchar(max),
				field7 varchar(max),
				field8 varchar(max),
				field9 varchar(max),
				field10 varchar(max),
				field11 varchar(max)
				)

			create clustered index ix_apachelog_ukey on #apachelog (ukey) with fillfactor = 60

			insert into #apachelog (widestring)
			select * from fact_weblogs_preview

			set @nRowsLoaded = @@ROWCOUNT

			insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('Ready to loop', @nUkeySource, @cWebserver)

			set @nCounter = 0

			while @nCounter <= @nRowsLoaded
			begin
				update #apachelog
					set field1 = dbo.fn_returnListItem(wideString, 1 + case when left(wideString, 1) = '-' then 1 else 0 end, ' '),
						field2 = dbo.fn_returnListItem(wideString, 2 + case when left(wideString, 1) = '-' then 1 else 0 end, ' '),
						field3 = dbo.fn_returnListItem(wideString, 3 + case when left(wideString, 1) = '-' then 1 else 0 end, ' '),
						field4 = dbo.fn_returnListItem(wideString, 4 + case when left(wideString, 1) = '-' then 1 else 0 end, ' '),
						field5 = dbo.fn_returnListItem(wideString, 5 + case when left(wideString, 1) = '-' then 1 else 0 end, ' '),
						field6 = dbo.fn_returnListItem(wideString, 6 + case when left(wideString, 1) = '-' then 1 else 0 end, ' '),
						field7 = dbo.fn_returnListItem(wideString, 7 + case when left(wideString, 1) = '-' then 1 else 0 end, ' '),
						field8 = dbo.fn_returnListItem(wideString, 8 + case when left(wideString, 1) = '-' then 1 else 0 end, ' '),
						field9 = dbo.fn_returnListItem(wideString, 9 + case when left(wideString, 1) = '-' then 1 else 0 end, ' '),
						field10 = dbo.fn_returnListItem(wideString, 10 + case when left(wideString, 1) = '-' then 1 else 0 end, ' '),
						field11 = dbo.fn_returnListItem(wideString, 11 + case when left(wideString, 1) = '-' then 1 else 0 end, ' ')
					where ukey >= @nCounter and ukey < @nCounter + 10000

				--set @nFieldCounter = 1

				--while @nFieldCounter <= 11
				--begin
				--	set @cSQLString = 'update #apachelog set field' + convert(varchar(20), @nFieldCounter) + ' = dbo.fn_returnListItem(wideString, ' + convert(varchar(20), @nFieldCounter) + ' + case when left(wideString, 1) = ''-'' then 1 else 0 end, '' '') where ukey >= ' + convert(varchar(20), @nCounter) + ' and ukey < ' + convert(varchar(20), @nCounter + 10000)
				--	exec sp_executeSQL @cSQLString

				--	set @nFieldCounter = @nFieldCounter + 1
				--end

				insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('Fields updated between ' + convert(varchar(20), @nCounter) + ' and ' + convert(varchar(20), @nCounter + 10000-1), @nUkeySource, @cWebserver)

				set @nCounter = @nCounter + 10000
			end

			truncate table #fact_weblogs_stage

			begin try
				insert into #fact_weblogs_stage (sourceIP, timeString, method, requestString, win32Status, requestStatus, bytes, referer, userAgent)
				select
					left(replace(replace(field1, '**', ' '), '"', ''), 100) as sourceIP,
					--replace(replace(field2, '**', ' '), '"', '') as sourceIP2,
					--replace(replace(field3, '**', ' '), '"', ''),
					left(replace(replace(field4, '**', ' '), '"', ''), 100) as timeString,
					left(replace(replace(field5, '**', ' '), '"', ''), 20) as method,
					left(replace(replace(field6, '**', ' '), '"', ''), 4000) as requestString,
					left(replace(replace(field7, '**', ' '), '"', ''), 500) as protocol,
					left(replace(replace(field8, '**', ' '), '"', ''), 500) as response,
					case when isnumeric(replace(replace(field9, '**', ' '), '"', '')) = 1 then replace(replace(field9, '**', ' '), '"', '') else null end as bytes,
					left(replace(replace(field10, '**', ' '), '"', ''), 1000) as referer,
					left(replace(replace(field11, '**', ' '), '"', ''), 1000) as userAgent
					from #apachelog

				insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('#fact_weblogs_stage populated (' + convert(varchar(20), @@rowcount) + ') from #apachelog', @nUkeySource, @cWebserver)

			end try
			begin catch

				insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('error populating #fact_weblogs_stage from #apachelog: ' + error_message(), @nUkeySource, @cWebserver)

			end catch
		end
		else
		begin

			--*********************************************************************************************************
			-- now, regardless of format type, write out the format file and hope for the best
			--*********************************************************************************************************

			delete from #formatfile where ukey >= 3 and left(formatString, 1) = char(9)

			-- mark the last row with the row terminator
			update #formatfile set formatString = replace(formatString, ' ', '\r\n') where ukey = (select max(ukey) from #formatfile)

			-- set the number of fields
			update #formatfile set formatString = convert(varchar(3), (select count(*) from #formatfile) - 2) where ukey = 2

			--*********************************************************************************************************
			--*********************************************************************************************************

			-- switch to ##formatfile

			set @cSQLString = 'truncate table ##formatfile_' + @cTimestamp
			insert into #results
			exec sp_executeSQL @cSQLString

			set @cSQLString = 'insert into ##formatfile_' + @cTimestamp + ' select * from #formatFile'
			insert into #results
			exec sp_executeSQL @cSQLString

			set @cSQLString = 'bcp "select formatString from ##formatfile_' + @cTimestamp + ' order by ukey, formatString" queryout ' + @cFormatFile + ' -c -T -S' + @cServerName

			--print @cSQLString

			insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('Writing format file', @nUkeySource, @cWebserver)

			truncate table #results

			begin try
				insert into #results
				exec master..xp_cmdshell @cSQLString
			end try
			begin catch
				set @cThisSubject = 'Unable to write format file ' + @cFormatFile + ''
				set @cThisMessage = 'Received error writing format file ' + @cFormatFile + '' + char(13) + char(13) + isnull(ERROR_MESSAGE(), 'N/A') + char(13) + char(13) + isnull(@cSQLString, 'NULL SQL STRING')

				select @cThisMessage = @cThisMessage + char(13) + isnull(wideString, '')
					from #results

				print @cThisMessage

				insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values (left(@cThisMessage, 10000), @nUkeySource, @cWebserver)

				if @cThisMessage not like '%being used by another process%'
					if exists (select [name] from master..sysdatabases where [name] = 'notification')
						insert into notification..notificationLog_stage (servername, severity, subject, message) values (@cWeblogPath, 2, @cThisSubject, @cThisMessage)

				continue
			end catch

			--*********************************************************************************************************
			-- we should have a usable format file at this point
			--*********************************************************************************************************

			--truncate table fact_weblogs_stage

			set @cSQLString = 'truncate table ##weblogs_stage_' + @cTimestamp
			insert into #results
			exec sp_executeSQL @cSQLString

			set @cSQLString = '
				bulk insert ##weblogs_stage_' + @cTimeStamp + '
					from ''' + @cModifiedFile + '''
					WITH
					(
						FIRSTROW = ' + case when @bReadHeader = 1 then '5' else '1' end + ',
						FIELDTERMINATOR ='' '',
						ROWTERMINATOR =''\n'',
						MAXERRORS = 1000,
						FORMATFILE = ''' + @cFormatFile + '''
					)'

			insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('Attempting import of ' + @cModifiedFile, @nUkeySource, @cWebserver)

			set @nUkeySourceFile = (select ukey from dm_sourceFiles where sourceFile = @cThisFile)

			begin try
				print @cSQLString
				exec sp_executeSQL @cSQLString
			end try
			begin catch
				set @cThisSubject = 'Unable to read from ' + @cModifiedFile + '.'
				set @cThisMessage = 'Received error reading real file ' + @cModifiedFile + '. ' + char(13) +
					replicate('=', 50) + char(13) +
					'Error Message:' + char(13) + isnull(ERROR_MESSAGE(), 'N/A') + char(13) +
					replicate('=', 50) + char(13) +
					'SQL String: ' + char(13) + isnull(@cSQLString, 'NULL SQL STRING') + char(13) +
					replicate('=', 50) + char(13) +
					'Output from call: '

				select @cThisMessage = @cThisMessage + char(13) + isnull(wideString, '')
					from #results

				print @cThisMessage

				insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values (left(@cThisMessage, 10000), @nUkeySource, @cWebserver)

				if @cThisMessage not like '%being used by another process%'
					if exists (select [name] from master..sysdatabases where [name] = 'notification')
							insert into notification..notificationLog_stage (servername, severity, subject, message) values (@cWeblogPath, 2, @cThisSubject, @cThisMessage)

				-- make a record of the attempt and failure
				if @nUkeySourceFile is null
					insert into dm_sourceFiles (sourceFile, webServer, webServerService, fileDate, fileSize, errors) values
						(@cThisFile,
							substring(@cThisFile, 3, charindex('\', substring(@cThisFile, 3, 99)) - 1),
							case when @cThisFile like '%W3SVC%'
								then left(substring(@cThisFile, charindex('W3SVC', @cThisFile), 99), charindex('\', substring(@cThisFile, charindex('W3SVC', @cThisFile), 99)) - 1)
								else '' end,
							@dFileDate, 0, 1
							)
				else
					update dm_sourceFiles
						set errors = isnull(errors, 0) + 1
						where ukey = @nUkeySourceFile

				if @cModifiedFile <> @cThisFile and @bDeleteFile = 1
				begin
					set @cSQLString = 'del "' + @cModifiedFile + '"'
					print @cSQLString

					exec master..xp_cmdshell @cSQLString
				end

				set @bDeleteFile = 0

				continue
			end catch


			if @cModifiedFile <> @cThisFile and @bDeleteFile = 1
			begin
				set @cSQLString = 'del "' + @cModifiedFile + '"'
				print @cSQLString

				exec master..xp_cmdshell @cSQLString
			end

			set @bDeleteFile = 0

			insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('Import complete', @nUkeySource, @cWebserver)

			set @cSQLString = 'del "' + @cFormatFile + '"'
			exec master..xp_cmdshell @cSQLString

			--*********************************************************************************************************
			-- and now we have data imported into the staging table
			--*********************************************************************************************************

			truncate table #fact_weblogs_stage

			set @cSQLString = 'select * from ##weblogs_stage_' + @cTimeStamp

			insert into #fact_weblogs_stage
			exec sp_executeSQL @cSQLString

		end

		set @nRowsLoaded = (select count(*) from #fact_weblogs_stage)

		insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('Rows loaded into #fact_weblogs_stage (' + convert(varchar(20), @nRowsLoaded) + ')', @nUkeySource, @cWebserver)

		if @nRowsLoaded = 0
		begin
			insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('File is empty', @nUkeySource, @cWebserver)
			continue
		end

		if @bIsApache = 1
		begin
			begin try
				update #fact_weblogs_stage with (tablock)
					set [date] = left(left(timeString, charindex(':', timeString) - 1), 20),
						[time] = left(substring(timeString, charindex(':', timeString) + 1, 8), 10)

				--		,
				--		method = case when method is null then left(replace(requestString, '"', ''), charindex(' ', replace(requestString, '"', ''))) else method end,
				--		requestString = rtrim(ltrim(substring(replace(requestString, '"', ''), charindex(' ', replace(requestString, '"', '')) + 1, 4000)))

				--update #fact_weblogs_stage with (tablock)
				--	set requestString = rtrim(left(requestString, len(requestString) - charindex(' ', reverse(requestString))))

				update #fact_weblogs_stage with (tablock)
					set uriStem = left(case when charindex('?', requestString) > 0 then left(requestString, charindex('?', requestString) - 1) else requestString end, 1000),
						queryString = case when charindex('?', requestString) > 0 then substring(requestString, charindex('?', requestString) + 1, 1000) else '' end
			end try
			begin catch
				insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('error updating #fact_weblogs_stage with APACHE fields: ' + error_message(), @nUkeySource, @cWebserver)
			end catch
		end

		select @dMinYMD = min(convert(dateTime, [date] + ' ' + [time])),
			@dMaxYMD = max(convert(dateTime, [date] + ' ' + [time]))
			from #fact_weblogs_stage
			where isDate([date] + ' ' + [time]) = 1

		update #fact_weblogs_stage with (tablock)
			set c_ip_raw = clientIP

		-- X-Forwarded-For names the visitor only when the request came through your own reverse
		-- proxy (a private or loopback address). Anyone else can write any address there, e.g. a
		-- verified bot's to dodge blocking, so from them the connecting address is what counts;
		-- it's also the address the firewall sees.
		if isnull(@bHasXForwardedFor, 0) = 1
		begin
			update #fact_weblogs_stage with (tablock)
				set clientIP = ltrim(rtrim(dbo.fn_returnListItem(xForwardedFor, 1, ',')))
				where xForwardedFor is not null
					and xForwardedFor <> ''
					and xForwardedFor <> '-'
					and dbo.fn_ipListMatch(dbo.fn_ipToBinary(c_ip_raw), 'private') is not null
		end

		update #fact_weblogs_stage
			set clientIP = left(clientIP, charindex(':', clientIP) - 1)
			where charindex(':', clientIP) > 0
				and charindex(':', clientIP) > 6	-- we want to strip off port numbers, not hide IPV6 info
				and isnull(clientIP, '') <> ''

		if @nUkeySourceFile is null
		begin
			insert into dm_sourceFiles (sourceFile, webServer, webServerService, fileDate, fileSize, minYMD, maxYMD) values
				(@cThisFile,
					substring(@cThisFile, 3, charindex('\', substring(@cThisFile, 3, 99)) - 1),
					case when @cThisFile like '%W3SVC%'
						then left(substring(@cThisFile, charindex('W3SVC', @cThisFile), 99), charindex('\', substring(@cThisFile, charindex('W3SVC', @cThisFile), 99)) - 1)
						else '' end,
					@dFileDate, @nFileSize, @dMinYMD, @dMaxYMD
					)

			set @nUkeySourceFile = scope_identity()
		end
		else
		begin
			-- if this is a source we have already processed, then remove record of it from the fact tables so we can repopulate

			insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('Deleting duplicates', @nUkeySource, @cWebserver)

			delete from fact_weblogs with (tablock) where ukey_sourceFile = @nUkeySourceFile and ymd >= @dMinYMD and ymd <= @dMaxYMD
			begin try
				set @cSQLCommand = 'delete from *tablename* where ukey_sourceFile = ' + convert(varchar(10), @nUkeySourceFile) + ' and ymd >= ''' + convert(varchar(20), @dMinYMD, 120) + ''' and ymd <= ''' + convert(varchar(20), @dMaxYMD, 120) + ''''
				exec pr_runOnAllPartitionTables 'fact_weblogs', @cSQLCommand
			end try
			begin catch
				insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values (error_message(), @nUkeySource, @cWebserver)
			end catch

			insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('Done deleting duplicates', @nUkeySource, @cWebserver)

			update dm_sourceFiles with (rowlock)
				set fileDate = @dFileDate,
					fileSize = @nFileSize,
					minYMD = @dMinYMD,
					maxYMD = @dMaxYMD,
					dateAdded = getDate()
				where ukey = @nUkeySourceFile
		end

		insert into dm_sites (webServer, webServerService)
		select a.webServer, a.webServerService
			from ( select distinct webServer, isnull(webServerService, '') as webServerService from dm_sourceFiles ) a
			left outer join dm_sites b on a.webServer = b.webServer
				and a.webServerService = b.webServerService
			where b.ukey is null

		update dm_sourceFiles
			set ukey_site = b.ukey
			from dm_sourceFiles a
			join dm_sites b on a.webServer = b.webServer
				and isnull(a.webServerService, '') = isnull(b.webServerService, '')
			where a.ukey_site is null

		set @nUkeySite = (select ukey_site from dm_sourceFiles where ukey = @nUkeySourceFile)

		insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('Adding dm_sourceIP', @nUkeySource, @cWebserver)

		begin try
			insert into dm_sourceIP (sourceIP)
			select a.sourceIP
				from ( select distinct isnull(sourceIP, '') as sourceIP from #fact_weblogs_stage ) a
				left outer join dm_sourceIP b on a.sourceIP = b.sourceIP
				where b.ukey is null
		end try
		begin catch
			set @cThisMessage = 'Error adding to dm_sourceIP:' + isnull(ERROR_MESSAGE(), 'N/A')

			insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values (left(@cThisMessage, 10000), @nUkeySource, @cWebserver)
			insert into notification.dbo.notificationLog_stage (servername, severity, subject, message) values (@@servername, 2, 'pr_importweblogs error adding to dm_sourceIP for ' + @cWebserver + '/' + convert(varchar(20), @nUkeySource), @cThisMessage)
		end catch

		insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('Adding dm_method', @nUkeySource, @cWebserver)

		begin try
			insert into dm_method (method)
			select a.method
				from ( select distinct isnull(method, '') as method from #fact_weblogs_stage ) a
				left outer join dm_method b on a.method = b.method
				where b.ukey is null

			insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('dm_method rows added (' + convert(varchar(20), @@rowcount) + ')', @nUkeySource, @cWebserver)
		end try
		begin catch
			set @cThisMessage = 'Error adding to dm_method:' + isnull(ERROR_MESSAGE(), 'N/A')

			insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values (left(@cThisMessage, 10000), @nUkeySource, @cWebserver)
			insert into notification.dbo.notificationLog_stage (servername, severity, subject, message) values (@@servername, 2, 'pr_importweblogs error adding to dm_method for ' + @cWebserver + '/' + convert(varchar(20), @nUkeySource), @cThisMessage)
		end catch

		insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('Adding dm_uriStem', @nUkeySource, @cWebserver)

		begin try
			insert into dm_uriStem (uriStem, isPage)
			select a.uriStem,
				case when a.uriStem not like '%gif%'
					and a.uriStem not like '%jpg%'
					and a.uriStem not like '%doc%'
					and a.uriStem not like '%ppt%'
					and a.uriStem not like '%mp4%'
					and a.uriStem not like '%png%'
					and a.uriStem not like '%dll%'
					and a.uriStem not like '%pdf%'
					and a.uriStem not like '%.axd'
					and a.uriStem not like '%.css'
					and a.uriStem not like '%.woff'
					and a.uriStem not like '%.woff2'
					and a.uriStem not like '%style.css%'
					and a.uriStem not like '%favicon.ico%'
					and a.uriStem not like '%css.aspx%'
					and not right(a.uriStem,3) = '.js'
					then 1
					else 0
					end
				from ( select distinct left(uriStem, 800) as uriStem from #fact_weblogs_stage ) a
				left outer join dm_uriStem b on a.uriStem = b.uriStem
				where b.ukey is null

			insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('dm_uriStem rows added (' + convert(varchar(20), @@rowcount) + ')', @nUkeySource, @cWebserver)
		end try
		begin catch
			set @cThisMessage = 'Error adding to dm_uriStem:' + isnull(ERROR_MESSAGE(), 'N/A')

			insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values (left(@cThisMessage, 10000), @nUkeySource, @cWebserver)
			insert into notification.dbo.notificationLog_stage (servername, severity, subject, message) values (@@servername, 2, 'pr_importweblogs error adding to dm_uriStem for ' + @cWebserver + '/' + convert(varchar(20), @nUkeySource), @cThisMessage)
		end catch

		insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('Adding dm_clientIP', @nUkeySource, @cWebserver)

		begin try
			if object_id('tempdb..#newIPs') is not null
				drop table #newIPs

			select distinct isnull(clientIP, '') as clientIP
				into #newIPs
				from #fact_weblogs_stage

			-- networkType and the datacenter flag are set for new addresses just below; the rest of
			-- the blocking is worked out daily by pr_clientIP_classify
			insert into dm_clientIP (clientIP, ipBinary)
			select a.clientIP, dbo.fn_ipToBinary(a.clientIP)
				from #newIPs a
				left outer join dm_clientIP b (nolock) on a.clientIP = b.clientIP
				where b.ukey is null

			insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('dm_clientIP rows added (' + convert(varchar(20), @@rowcount) + ')', @nUkeySource, @cWebserver)

			-- 66.249.84.160,108.162.246.187,172.16.164.220,172.16.164.220
			update dm_clientIP
				set octet1 = weblogs.dbo.fn_returnListItem(left(clientIP, charindex(',', clientIP)-1), 1, '.'),
					octet2 = weblogs.dbo.fn_returnListItem(left(clientIP, charindex(',', clientIP)-1), 2, '.'),
					octet3 = weblogs.dbo.fn_returnListItem(left(clientIP, charindex(',', clientIP)-1), 3, '.'),
					octet4 = weblogs.dbo.fn_returnListItem(left(clientIP, charindex(',', clientIP)-1), 4, '.')
				-- select top 100 left(clientIP, charindex(',', clientIP)-1), *
				from dm_clientIP
				where charindex('.', left(clientIP, 4)) > 0
					and charindex(',', clientIP) > 0
					and isnumeric(left(clientIP, 1)) = 1
					and (charindex(':', clientIP) = 0 or (charindex(':', clientIP) > charindex(',', clientIP)))
					and octet1 is null
					and isnumeric(weblogs.dbo.fn_returnListItem(left(clientIP, charindex(',', clientIP)-1), 1, '.')) = 1
					and isnumeric(weblogs.dbo.fn_returnListItem(left(clientIP, charindex(',', clientIP)-1), 2, '.')) = 1
					and isnumeric(weblogs.dbo.fn_returnListItem(left(clientIP, charindex(',', clientIP)-1), 3, '.')) = 1
					and isnumeric(weblogs.dbo.fn_returnListItem(left(clientIP, charindex(',', clientIP)-1), 4, '.')) = 1
	
			-- 66.249.84.160
			update dm_clientIP
				set octet1 = weblogs.dbo.fn_returnListItem(clientIP, 1, '.'),
					octet2 = weblogs.dbo.fn_returnListItem(clientIP, 2, '.'),
					octet3 = weblogs.dbo.fn_returnListItem(clientIP, 3, '.'),
					octet4 = weblogs.dbo.fn_returnListItem(clientIP, 4, '.')
				-- select top 100 *, weblogs.dbo.fn_returnListItem(clientIP, 1, '.'), weblogs.dbo.fn_returnListItem(clientIP, 2, '.'), weblogs.dbo.fn_returnListItem(clientIP, 3, '.'), weblogs.dbo.fn_returnListItem(clientIP, 4, '.')
				from dm_clientIP
				where charindex('.', clientIP) > 0 
					and charindex(':', clientIP) = 0 
					and isnumeric(left(clientIP, 1)) = 1
					and dbo.fn_occurs('.', clientIP) = 3
					and charindex(',', clientIP) = 0
					and octet1 is null
					and isnumeric(weblogs.dbo.fn_returnListItem(clientIP, 1, '.')) = 1
					and isnumeric(weblogs.dbo.fn_returnListItem(clientIP, 2, '.')) = 1
					and isnumeric(weblogs.dbo.fn_returnListItem(clientIP, 3, '.')) = 1
					and isnumeric(weblogs.dbo.fn_returnListItem(clientIP, 4, '.')) = 1

			-- 66.249.84.160:57548
			update dm_clientIP
				set octet1 = weblogs.dbo.fn_returnListItem(left(clientIP, charindex(':', clientIP)-1), 1, '.'),
					octet2 = weblogs.dbo.fn_returnListItem(left(clientIP, charindex(':', clientIP)-1), 2, '.'),
					octet3 = weblogs.dbo.fn_returnListItem(left(clientIP, charindex(':', clientIP)-1), 3, '.'),
					octet4 = weblogs.dbo.fn_returnListItem(left(clientIP, charindex(':', clientIP)-1), 4, '.')
				-- select top 100 *, weblogs.dbo.fn_returnListItem(left(clientIP, charindex(':', clientIP)-1), 1, '.'), weblogs.dbo.fn_returnListItem(left(clientIP, charindex(':', clientIP)-1), 2, '.'),weblogs.dbo.fn_returnListItem(left(clientIP, charindex(':', clientIP)-1), 3, '.'),weblogs.dbo.fn_returnListItem(left(clientIP, charindex(':', clientIP)-1), 4, '.')
				from dm_clientIP
				where charindex('.', left(clientIP, 4)) > 0
					and charindex(':', clientIP) > 0
					and isnumeric(left(clientIP, 1)) = 1
					and (charindex(',', clientIP) = 0 or (charindex(':', clientIP) < charindex(',', clientIP)))
					and octet1 is null
					and isnumeric(weblogs.dbo.fn_returnListItem(left(clientIP, charindex(':', clientIP)-1), 1, '.')) = 1
					and isnumeric(weblogs.dbo.fn_returnListItem(left(clientIP, charindex(':', clientIP)-1), 2, '.')) = 1
					and isnumeric(weblogs.dbo.fn_returnListItem(left(clientIP, charindex(':', clientIP)-1), 3, '.')) = 1
					and isnumeric(weblogs.dbo.fn_returnListItem(left(clientIP, charindex(':', clientIP)-1), 4, '.')) = 1

			insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('dm_clientIP octets set (' + convert(varchar(20), @@rowcount) + ')', @nUkeySource, @cWebserver)

			if object_id('tempdb..#newIPs') is not null
				drop table #newIPs
		end try
		begin catch
			set @cThisMessage = 'Error adding to dm_clientIP:' + isnull(ERROR_MESSAGE(), 'N/A')

			insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values (left(@cThisMessage, 10000), @nUkeySource, @cWebserver)
			insert into notification.dbo.notificationLog_stage (servername, severity, subject, message) values (@@servername, 2, 'pr_importweblogs error adding to dm_clientIP for ' + @cWebserver + '/' + convert(varchar(20), @nUkeySource), @cThisMessage)

		end catch

		-- classify the new addresses now (network type; datacenter addresses marked not human), so the
		-- day's reports see them correctly instead of waiting for the daily bot detection job
		begin try
			exec dbo.pr_clientIP_classify @nBatchSize = 50000, @bNewOnly = 1
		end try
		begin catch
			insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values (left('Error classifying new client IPs: ' + isnull(ERROR_MESSAGE(), 'N/A'), 10000), @nUkeySource, @cWebserver)
		end catch

		-- *****************************************************************************************************************
		-- *****************************************************************************************************************

		insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('Adding dm_userAgent', @nUkeySource, @cWebserver)

		-- select top 100 * from fact_weblogs_stage order by len(userAgent) desc
		begin try

			select distinct left(isnull(userAgent, ''), 900) as userAgent
				into #allAgents
				from #fact_weblogs_stage

			-- isHuman, isMalicious and the bot columns come from the rules in dm_userAgentRule
			-- (fn_classifyUserAgent); pr_userAgents_reclassify revisits them daily as rules change
			insert into dm_userAgent (userAgent, isHuman, browsername, serviceName, osName, isMalicious,
				botCategory, botName, claimsFamily, ukey_rule, classifiedDate)
			select a.userAgent,
				c.isHuman,
				dbo.fn_decodeUserAgent_browser(a.userAgent) as browserName,
				dbo.fn_decodeUserAgent_service(a.userAgent) as serviceName,
				dbo.fn_decodeUserAgent_os(a.userAgent) as osName,
				c.isMalicious,
				c.botCategory, c.botName, c.claimsFamily, c.ukey_rule, getdate()
				from #allAgents a
				left outer join dm_userAgent b on a.userAgent = b.userAgent
				cross apply dbo.fn_classifyUserAgent(a.userAgent) c
				where b.userAgent is null

			insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('dm_userAgent rows added (' + convert(varchar(20), @@rowcount) + ')', @nUkeySource, @cWebserver)

			drop table #allAgents
		end try
		begin catch
			set @cThisMessage = 'Error adding to dm_userAgent:' + isnull(ERROR_MESSAGE(), 'N/A')

			insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values (left(@cThisMessage, 10000), @nUkeySource, @cWebserver)
			insert into notification.dbo.notificationLog_stage (servername, severity, subject, message) values (@@servername, 2, 'pr_importweblogs error adding to dm_userAgent for ' + @cWebserver + '/' + convert(varchar(20), @nUkeySource), @cThisMessage)
		end catch

		insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('Adding to the fact table', @nUkeySource, @cWebserver)

		begin try
			insert into fact_weblogs (ukey_sourceFile, ukey_site, ymd,
				ukey_sourceIP, ukey_method, ukey_uriStem, queryString, ukey_clientIP, ukey_userAgent,
				[requestStatus],[requestSubStatus],[win32Status],
				referer, siteName, cookie, hostName, timeTaken, bytes,
				xforwardedfor, clientIPRaw
				)
			SELECT @nUkeySourceFile as ukey_sourceFile,
				@nUkeySite as ukey_site,
				convert(dateTime, [date] + ' ' + [time]) as ymd,
				b.ukey as ukey_sourceIP,
				c.ukey as ukey_method,
				d.ukey as ukey_uriStem,
				a.queryString,
				f.ukey as ukey_clientIP,
				g.ukey as ukey_userAgent,
				[requestStatus],[requestSubStatus],[win32Status],
				left(a.referer, 1000),
				a.siteName,
				left(a.cookie, 2000),
				a.hostName, a.timeTaken, a.bytes,
				a.xForwardedFor,
				a.c_ip_raw


				FROM #fact_weblogs_stage a
				left outer join dm_sourceIP b (nolock) on isnull(a.sourceIP, '') = b.sourceIP
				left outer join dm_method c (nolock) on isnull(a.method, '') = c.method
				left outer join dm_uriStem d (nolock) on isnull(a.uriStem, '') = d.uriStem
				left outer join dm_clientIP f (nolock) on isnull(a.clientIP, '') = f.clientIP
				left outer join dm_userAgent g (nolock) on isnull(a.userAgent, '') = g.userAgent
				where isDate([date] + ' ' + [time]) = 1

			if @@rowcount = 0
			begin
				insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('No rows were inserted. Is there a NULL value?', @nUkeySource, @cWebserver)

				select * from #fact_weblogs_stage

				return
			end
		end try
		begin catch
			set @cThisMessage = 'Error adding to fact_weblogs:' + isnull(ERROR_MESSAGE(), 'N/A')

			insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values (left(@cThisMessage, 10000), @nUkeySource, @cWebserver)
			insert into notification.dbo.notificationLog_stage (servername, severity, subject, message) values (@@servername, 2, 'pr_importweblogs error adding to fact_weblogs for ' + @cWebserver + '/' + convert(varchar(20), @nUkeySource), @cThisMessage)
		end catch

		insert into fact_weblogs_stage_hist (stepName, ukey_source, webserver) values ('Truncating stage table', @nUkeySource, @cWebserver)

		truncate table #fact_weblogs_stage

		update dm_sourceFiles set rowsLoaded = @nRowsLoaded where ukey = @nUkeySourceFile
	end

	if object_id('tempdb..#filestoimport') is not null
		drop table #filesToImport

	if object_id('tempdb..#formatfile') is not null
		drop table #formatfile

	if object_id('tempdb..#results') is not null
		drop table #results

	if object_id('tempdb..#fact_weblogs_stage') is not null
		drop table #fact_weblogs_stage

	update dm_sources
		set lastCheck = getDate()
		where ukey = @nUkeySource

	if object_id('tempdb..##weblogs_preview_' + @cTimestamp) is not null
	begin
		set @cSQLString = 'drop table ##weblogs_preview_' + @cTimestamp
		exec sp_executeSQL @cSQLString
	end

	if object_id('tempdb..##weblogs_stage_' + @cTimestamp) is not null
	begin
		set @cSQLString = 'drop table ##weblogs_stage_' + @cTimestamp
		exec sp_executeSQL @cSQLString
	end

	if object_id('tempdb..##formatfile_' + @cTimestamp) is not null
	begin
		set @cSQLString = 'drop table ##formatfile_' + @cTimestamp
		exec sp_executeSQL @cSQLString
	end

end
GO
IF OBJECT_ID(N'dbo.pr_mart_site') IS NOT NULL DROP PROCEDURE [dbo].[pr_mart_site]
GO
/****** Object:  StoredProcedure [dbo].[pr_mart_site]    Script Date: 12/17/2026 10:08:30 AM ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
-- ================================================================================================
-- Weblogs.dbo.pr_mart_site
--
-- Rebuilds mart_site_byday for a date range (default: everything in v_fact_weblogs_all): each
-- site's requests, errors, uniques and page views per day, split into human and non-human.
--
-- Left out entirely, since they aren't visitors:
--   - a reverse proxy's second copy of each request (the backend site logs the proxy, 127.0.0.1,
--     as the client, with the visitor only in X-Forwarded-For)
--   - private addresses and the 'Allow list' (your own and your team's addresses), going by
--     dm_clientIP.networkType from pr_clientIP_classify
--
-- A request is human when its user agent is human (dm_userAgent.isHuman), its address isn't
-- flagged (dm_clientIP.isBlocked) or on a verified bot, business or datacenter network, and,
-- with 'Bot Detection - Require Engagement' on (1, the default), the visitor engaged that day:
--   - loaded at least two different files successfully (a page and its styles, scripts or
--     images; redirects don't count), or sent a cookie. A crawler fetches one page and leaves.
--   - and their user agent isn't a farm's: one used that day from 'Bot Detection - Farm Agent
--     Addresses' (25) or more addresses, fewer than 'Farm Agent Engaged Percent' (20%) of which
--     engaged. Residential proxy networks spread a crawl this way, a request or two per address.
-- A visitor is the address (without any port) and user agent, per site and day.
--
-- exec pr_mart_site '2025-07-01', '2025-09-20'
-- select min(ymd) from mart_site_byday
-- ================================================================================================

-- exec pr_mart_site '2026-12-16', '2026-12-17'
CREATE procedure [dbo].[pr_mart_site] (@dStartDate dateTime = null, @dEndDate dateTime = null)
as
begin
	-- declare @dStartdate dateTime, @dEndDate dateTime

	declare @bEngagement bit = case when dbo.fn_botSetting('Bot Detection - Require Engagement', 1) = 1 then 1 else 0 end
	declare @nFarmAddresses int = dbo.fn_botSetting('Bot Detection - Farm Agent Addresses', 25)
	declare @nFarmEngaged int = dbo.fn_botSetting('Bot Detection - Farm Agent Engaged Percent', 20)

	if @dStartDate is null
		set @dStartDate = (select convert(varchar(10), min(ymd), 120) from v_fact_weblogs_all (nolock))

	if @dEndDate is null
		set @dEndDate = (select convert(varchar(10), max(ymd), 120) from v_fact_weblogs_all (nolock))

	set @dStartDate = convert(varchar(10), @dStartDate, 120)
	set @dEndDate = convert(varchar(10), @dEndDate, 120)

	if object_id('tempdb..#requests') is not null
		drop table #requests

	-- visitorIP: the address without any port (one visitor, however many connections);
	-- isHuman: worked out below
	select a.*, convert(varchar(100), a.ukey_clientIP) as visitorIP, convert(bit, 0) as isHuman
		into #requests
		from v_fact_weblogs_all a (nolock)
		where a.ymd >= @dStartDate
			and a.ymd < dateAdd(day, 1, @dEndDate)

	-- (these filters stay out of the select above: the partitioned view only prunes its member
	-- tables on ymd, and any other condition there can turn into a scan of every table)

	-- internal traffic: private addresses and the allow list
	-- (dm_clientIP index ix_clientIP_networkType_ukey)
	delete a
		from #requests a
		join dm_clientIP c (nolock) on a.ukey_clientIP = c.ukey
		where c.networkType in ('private', 'allow')
			-- a reverse proxy's second copy of each request
			or isnull(a.clientIPRaw, '') in ('127.0.0.1', '::1')

	update a
		set visitorIP = isnull(convert(varchar(100), c.ipBinary, 1), c.clientIP),
			isHuman = case
				when b.isHuman = 1 and isnull(c.isBlocked, 0) = 0
					and not isnull(c.networkType, '') in ('bot', 'business', 'datacenter')
				then 1 else 0 end
		from #requests a
		join dm_userAgent b (nolock) on a.ukey_userAgent = b.ukey
		join dm_clientIP c (nolock) on a.ukey_clientIP = c.ukey

	-- *********************************************************************************************
	-- Engagement: did each visitor that looks human behave like a person?
	-- *********************************************************************************************
	if @bEngagement = 1
	begin
		if object_id('tempdb..#visitors') is not null
			drop table #visitors

		select a.ukey_site, convert(varchar(10), a.ymd, 120) as ymd, a.visitorIP, a.ukey_userAgent,
				case when count(distinct case when a.requestStatus in ('200', '206', '304') then a.ukey_uriStem end) >= 2
					or max(case when isnull(a.cookie, '') not in ('', '-') then 1 else 0 end) = 1
					then 1 else 0 end as isEngaged
			into #visitors
			from #requests a
			where a.isHuman = 1
			group by a.ukey_site, convert(varchar(10), a.ymd, 120), a.visitorIP, a.ukey_userAgent

		create clustered index ix_visitors on #visitors (ukey_site, ymd, visitorIP, ukey_userAgent)

		-- farms: a user agent used from many addresses in a day, almost none of which engaged
		if object_id('tempdb..#farms') is not null
			drop table #farms

		select ymd, ukey_userAgent
			into #farms
			from #visitors
			group by ymd, ukey_userAgent
			having count(distinct visitorIP) >= @nFarmAddresses
				and sum(isEngaged) * 100 < count(*) * @nFarmEngaged

		update a
			set isHuman = 0
			from #requests a
			join #visitors v on v.ukey_site = a.ukey_site
				and v.ymd = convert(varchar(10), a.ymd, 120)
				and v.visitorIP = a.visitorIP
				and v.ukey_userAgent = a.ukey_userAgent
			where a.isHuman = 1
				and (v.isEngaged = 0
					or exists (select 1 from #farms f where f.ymd = v.ymd and f.ukey_userAgent = v.ukey_userAgent))
	end

	-- *********************************************************************************************
	-- Requests and errors
	-- *********************************************************************************************
	delete from mart_site_byday where ymd >= @dStartDate and ymd <= @dEndDate

	insert into mart_site_byday (ukey_site, ymd, serverHours, logFiles, requests, pageNotFoundErrors, allErrors)
	select
		a.ukey_site,
		convert(varchar(10), ymd, 120) as ymd,
		count(distinct convert(varchar(2), datePart(hour, ymd))) as serverHours,
		count(distinct a.ukey_sourceFile) as logFiles,

		count(a.ukey) as requests,
		sum(case when a.requestStatus = '404' then 1 else 0 end) as pageNotFoundErrors,
		sum(case when a.requestStatus like '4%' or a.requestStatus like '5%' then 1 else 0 end) as allErrors

		from #requests a

		group by ukey_site, convert(varchar(10), ymd, 120)

	-- *********************************************************************************************
	-- Uniques: a session where the site sets one, otherwise the address and user agent
	-- *********************************************************************************************
	update mart_site_byday
		set uniques = b.uniques,
			uniques_human = b.uniques_human,
			requests_human = b.requests_human,
			uniques_nonhuman = b.uniques_nonhuman,
			requests_nonhuman = b.requests_nonhuman
		from mart_site_byday a
		join (
			select
				ukey_site,
				convert(varchar(10), a.ymd, 120) as ymd,

				count(distinct case
					when isnull(a.appSessionID, '') <> '' then appSessionID
					when isnull(a.sessionID, '') <> '' then sessionID
					else a.visitorIP
					end +
					convert(varchar(20), a.ukey_userAgent)
					) as uniques,
				count(distinct case
					when a.isHuman = 0 then null
					when isnull(a.appSessionID, '') <> '' then appSessionID
					when isnull(a.sessionID, '') <> '' then sessionID
					else a.visitorIP
					end +
					convert(varchar(20), a.ukey_userAgent)
					) as uniques_human,
				sum(case when a.isHuman = 1 then 1 else 0 end) as requests_human,

				count(distinct case
					when a.isHuman = 1 then null
					when isnull(a.appSessionID, '') <> '' then appSessionID
					when isnull(a.sessionID, '') <> '' then sessionID
					else a.visitorIP
					end +
					convert(varchar(20), a.ukey_userAgent)
					) as uniques_nonhuman,
				sum(case when a.isHuman = 0 then 1 else 0 end) as requests_nonhuman

				from #requests a
				group by a.ukey_site, convert(varchar(10), a.ymd, 120)
			) b on a.ukey_site = b.ukey_site
			and a.ymd = b.ymd

	-- *********************************************************************************************
	-- Page views
	-- *********************************************************************************************
	select
		a.ukey_site,
		a.ukey_uristem,
		a.ukey_userAgent,
		a.ukey_clientIP,
		a.requestStatus,
		convert(varchar(10), ymd, 120) as ymd,
		count(*) as numRequests,
		sum(case when a.isHuman = 1 then 1 else 0 end) as numRequests_human,

		count(distinct
			case
				when isnull(appSessionID, '') <> '' then appSessionID
				when isnull(sessionID, '') <> '' then sessionID
				else visitorIP
				end +
				convert(varchar(20), ukey_userAgent)
			) as uniques,

		avg(timeTaken) as pageLoadTime

		into #results

		from #requests a

		group by convert(varchar(10), ymd, 120), datePart(hour, ymd),
			a.ukey_site,
			a.ukey_clientIP,
			a.ukey_uristem,
			a.ukey_userAgent,
			a.requestStatus

	-- grab these details from the other mart tables
	update mart_site_byday
		set pageviews = b.pageviews,
			pageRequests = b.pageRequests,
			pageviews_human = b.pageviews_human,
			pageRequests_human = b.pageRequests_human,
			pageviews_nonhuman = b.pageviews_nonhuman,
			pageRequests_nonhuman = b.pageRequests_nonhuman,
			pageLoadTime = b.pageLoadTime,
			errorPageviews = b.errorPageviews,
			errorPageviews_human = b.errorPageviews_human,
			errorPageviews_nonHuman = b.errorPageviews_nonhuman
		from mart_site_byday a
		join (
			select
				ukey_site,
				ymd,
				sum(convert(bigint, case when requestStatus <> '404' then numRequests else 0 end)) as pageviews,
				sum(convert(bigint, numRequests)) as pageRequests,
				sum(convert(bigint, case when requestStatus <> '404' then numRequests_human else 0 end)) as pageviews_human,
				sum(convert(bigint, numRequests_human)) as pageRequests_human,
				sum(convert(bigint, case when requestStatus <> '404' then numRequests - numRequests_human else 0 end)) as pageviews_nonhuman,
				sum(convert(bigint, numRequests - numRequests_human)) as pageRequests_nonhuman,
				avg(convert(bigint, pageLoadTime)) as pageLoadTime,

				sum(convert(bigint, case when requestStatus like '4%' or requestStatus like '5%' then numRequests else 0 end)) as errorPageviews,
				sum(convert(bigint, case when requestStatus like '4%' or requestStatus like '5%' then numRequests_human else 0 end)) as errorPageviews_human,
				sum(convert(bigint, case when requestStatus like '4%' or requestStatus like '5%' then numRequests - numRequests_human else 0 end)) as errorPageviews_nonhuman

				from (
					select
						a.ukey_site,
						a.requestStatus,
						a.ymd,
						sum(numRequests) as numRequests,
						sum(numRequests_human) as numRequests_human,
						sum(uniques) as uniques,
						sum(pageLoadTime * numRequests) / sum(numRequests) as pageLoadTime

						from #results a
						join dm_uriStem b (nolock) on a.ukey_uriStem = b.ukey
							and b.isPage = 1

						group by a.ymd, a.ukey_site, a.requestStatus
					) a
				group by ukey_site, ymd
			) b on a.ukey_site = b.ukey_site
			and a.ymd = b.ymd
		where a.ymd >= @dStartDate
			and a.ymd < dateAdd(day, 1, @dEndDate)

end
GO
EXEC dbo.pr_botDetection_seed
GO
PRINT 'Done. Now run the backfill.'
GO
