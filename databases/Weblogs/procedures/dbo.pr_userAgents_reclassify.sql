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
