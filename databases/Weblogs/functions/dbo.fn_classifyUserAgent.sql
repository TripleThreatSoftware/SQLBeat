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
