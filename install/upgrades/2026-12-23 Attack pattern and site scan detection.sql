-- ================================================================================================
-- SQLBeat upgrade, December 2026: attack pattern and site scan detection
--
-- For an existing SQLBeat installation. Safe to run more than once. Run it in SSMS or with sqlcmd.
--
-- pr_maintainIPBlockList now also blocks:
--   - requests with attack code or system paths in the URL (HttpContext, System.Environment,
--     Response.Write, WinSxS, web.config, cookieless (S(, .env, .git) and backslash traversal (..\)
--   - addresses with 3 or more URLs in a day rejected by HTTP.sys (400, win32 2148734208)
--   - site scans: 4xx responses on 4 or more different sites within one 30 minute window
--     (new reason 'site-scan')
-- The new checks look back 24 hours; addresses they block stay blocked until a clean week, as
-- before. Allow-listed and verified bot addresses are still never blocked.
-- ================================================================================================
USE [Notification]
GO
IF OBJECT_ID(N'dbo.pr_maintainIPBlockList', N'P') IS NOT NULL
	DROP PROCEDURE dbo.pr_maintainIPBlockList
GO
/****** Object:  StoredProcedure [dbo].[pr_maintainIPBlockList]    Script Date: 12/19/2026 10:20:30 AM ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
-- ================================================================================================
-- Notification.dbo.pr_maintainIPBlockList
--
-- Builds maliciousIPs, the addresses misbehaving in the last three weeks, and marks them not
-- human in Weblogs.dbo.dm_clientIP (isBlocked, blockReason, lastBadDate). Run every few minutes
-- by the "Monitor - Malicious activity" job, so attacks are blocked as they happen; the daily
-- "Monitor - Weblogs - Bot Detection" job keeps the lists and classifications it uses current.
-- Evidence:
--   malicious-agent  requests with a user agent marked malicious (dm_userAgent.isMalicious)
--   sql-login        failed SQL Server logins in the error log
--   attack-request   requests for attack paths (.php, wp-, cgi-bin, ../ ...), attack code in the
--                    URL (HttpContext, System.Environment, WinSxS, web.config ...), backslash
--                    traversal (..\), and repeated URLs rejected by HTTP.sys (400, win32 2148734208)
--   site-scan        4xx responses on 4 or more different sites within 30 minutes
--   impersonator     a user agent claiming a verifiable bot (Googlebot, Bingbot, GPTBot...)
--                    from an address not on that operator's published list
-- Addresses on the private, allow and verified bot lists (Weblogs.dbo.dm_ipListSource) are
-- never blocked. maliciousIPs is what the firewall blocks, so if any verified bot list
-- (search, ai, fetcher, monitoring) is missing or older than 'Bot Detection - Bot List Max Age
-- Hours' (168, a week), the run stops before changing it: the current list stays, and an alert is
-- staged (at most every 6 hours). Disable a list (isEnabled = 0) to stop relying on it. IPv4 and IPv6 are both handled. pr_clientIP_classify unblocks residential and
-- mobile addresses once they have been clean for a while.
--
-- exec pr_maintainIPBlockList
-- select top 1000 * from maliciousIPs a join maliciousIPReasons b on a.ukey = b.ukey_maliciousIP order by a.ymd desc

-- select * from maliciousIPs where ipAddress = '95.108.213.219'
-- select * from maliciousIPReasons where ukey_maliciousIP = 4661

-- select * from notificationLog where subject like '%ip%blocked%' order by ymd desc
-- select * from notificationLog_stage where subject like '%ip%blocked%' order by ymd desc
-- ================================================================================================
CREATE procedure [dbo].[pr_maintainIPBlockList]
as
begin
	-- return

	declare @cSQLString nvarchar(4000)
	declare @cSubject varchar(500)
	declare @cBody varchar(max)
	declare @cMissingLists varchar(4000)
	declare @dRunStart dateTime = getDate()
	declare @nWeblogTimeZoneHourOffset int = 0

	set @nWeblogTimeZoneHourOffset = datediff(hour, GETUTCDATE(), getDate())

	--declare @dNewestWeblog dateTime = (select max(ymd) from weblogs.dbo.v_fact_weblogs_all a (nolock))

	---- in this case weblogs are being written in a different timezone
	--if @dNewestWeblog > getDate()
	--begin
	--	--select @dNewestWeblog, getDate()
	--	set @nWeblogTimeZoneHourOffset = datediff(hour, GETUTCDATE(), getDate())

	--	--select @nWeblogTimeZoneHourOffset
	--end

	-- ********************************************************************************************************************
	-- ********************************************************************************************************************
	-- Safety first: verified bots (Googlebot, Bingbot...) are exempt only because their addresses are on their
	-- operators' published lists. If one of those lists is missing or stale, this run could block a real crawler at the
	-- firewall, so stop before anything changes.

	select @cMissingLists = isnull(@cMissingLists + ', ', '') + s.listName
		from weblogs.dbo.dm_ipListSource s (nolock)
		where s.isEnabled = 1
			and s.category in ('search', 'ai', 'fetcher', 'monitoring')
			and (s.lastSuccess is null
				or s.lastSuccess < dateadd(hour, -1 * weblogs.dbo.fn_botSetting('Bot Detection - Bot List Max Age Hours', 168), getDate())
				or not exists (select 1 from weblogs.dbo.dm_ipListRangeMerged m (nolock) where m.ukey_source = s.ukey))
		order by s.listName

	if @cMissingLists is not null
	begin

		-- this runs every few minutes, so alert at most every 6 hours; and don't fail the job step,
		-- so the job's other steps keep running
		if not exists (select 1 from notification.dbo.notificationLog_stage (nolock)
				where subject like 'IP block list NOT updated%' and ymd >= dateadd(hour, -6, getDate()))
			and not exists (select 1 from notification.dbo.notificationLog (nolock)
				where subject like 'IP block list NOT updated%' and ymd >= dateadd(hour, -6, getDate()))
		begin
			set @cSubject = 'IP block list NOT updated @ ' + convert(varchar(20), getDate(), 120)
			set @cBody = 'pr_maintainIPBlockList is stopping without changing maliciousIPs, so the firewall keeps its current list '
				+ 'and new attacks are not being blocked. These verified bot lists are missing or stale, and their crawlers '
				+ 'could otherwise be blocked:<br>' + @cMissingLists
				+ '<br>Check Weblogs.dbo.dm_ipListSource (lastStatus) and run exec Weblogs.dbo.pr_ipLists_refresh.'
			insert into notification.dbo.notificationLog_stage (serverName, severity, subject, message) values (@@servername, 3, @cSubject, left(@cBody, 8000))
		end
		print 'pr_maintainIPBlockList: verified bot lists missing or stale (' + @cMissingLists + '). maliciousIPs not changed.'
		return

	end

	-- ********************************************************************************************************************
	-- ********************************************************************************************************************
	-- Malicious UserAgents
	

	if object_id('tempdb..#useragents') is not null
		drop table #useragents

	-- select * from #useragents
	select
		c.clientIP,
		count(*) as numRequests,
		min(d.uriStem + case when isnull(a.querystring, '') <> '-' then isnull('?' + a.querystring, '') else '' end) as ex1,
		max(d.uriStem + case when isnull(a.querystring, '') <> '-' then isnull('?' + a.querystring, '') else '' end) as ex2,
		min(dateadd(hour, @nWeblogTimeZoneHourOffset, a.ymd)) as minYMD,
		max(dateadd(hour, @nWeblogTimeZoneHourOffset, a.ymd)) as maxYMD,
		min(b.userAgent) as minAgent,
		max(b.userAgent) as maxAgent
		into #useragents
		-- select *
		from weblogs.dbo.v_fact_weblogs_all a (nolock)
		join weblogs.dbo.dm_useragent b (nolock) on a.ukey_userAgent = b.ukey
			and b.isMalicious = 1
		join weblogs.dbo.dm_clientIP c (nolock) on a.ukey_clientIP = c.ukey
		join weblogs.dbo.dm_uristem d (nolock) on a.ukey_uriStem = d.ukey
		where a.ymd >= dateadd(week, -3, getDate())
		group by c.clientIP
		order by max(dateadd(hour, @nWeblogTimeZoneHourOffset, a.ymd)) desc

	-- ********************************************************************************************************************
	-- ********************************************************************************************************************
	-- SQL brute force attacks

	if object_id('tempdb..#hackattempts') is not null
		drop table #hackattempts

	-- select * from #hackattempts
	select
		rtrim(ltrim(replace(replace(substring(logMessage, charindex('CLIENT:', logMessage), 100), 'CLIENT: ', ''), ']', ''))) as ipAddress,
		count(*) as numAttempts,
		min(ymd) as minYMD,
		max(ymd) as maxYMD
		into #hackattempts
		-- select *
		from sqlErrorLog  (nolock)
		where logMessage like '%login failed%'
			--and not logMessage like '%could not find a login%'
			--and not logMessage like '%password did not match%'
			and ymd >= dateadd(week, -3, getDate())
		group by rtrim(ltrim(replace(replace(substring(logMessage, charindex('CLIENT:', logMessage), 100), 'CLIENT: ', ''), ']', '')))
		order by max(ymd) desc


	-- ********************************************************************************************************************
	-- ********************************************************************************************************************
	-- malicious weblog requests

	if object_id('tempdb..#maliciousrequests') is not null
		drop table #maliciousrequests

	select
		b.clientIP as ipAddress,
		count(*) as numAttempts,
		min(dateadd(hour, @nWeblogTimeZoneHourOffset, a.ymd)) as minYMD,
		max(dateadd(hour, @nWeblogTimeZoneHourOffset, a.ymd)) as maxYMD,
		max(c.uriStem) as maxURI,
		max(a.queryString) as maxQuerystring
		into #maliciousRequests
		from weblogs.dbo.v_fact_weblogs_all a (nolock)
		join weblogs.dbo.dm_clientIP b (nolock) on a.ukey_clientIP = b.ukey
		join weblogs.dbo.dm_uriStem c (nolock) on a.ukey_uriStem = c.ukey

		--join #maliciousURIStems d on a.ukey_site = d.ukey_site
		--	and a.ukey_uriStem = d.ukey_uriStem

		where a.ymd >= dateadd(week, -3, getDate())
			and (
				--d.isMalicious = 1
				--or
				 (
					c.uriStem like '%.php'
					or c.uriStem like '%wp-includes%'
					or c.uriStem like '%/wp%'
					or c.uriStem like '%wordpress%'
					or c.uriStem like '%geoserver%'
					or c.uriStem like '%cgi-bin%'
					or c.uriStem like '%sysdate%'
					or c.uriStem like '%sleep%'
					or charindex('xor', c.uristem) > 0
					or charindex('../', a.querystring) > 0
					or charindex('array', a.querystring) > 0
					--or charindex('function', a.querystring) > 0
					or charindex('php:', a.querystring) > 0
					or charindex('action=', a.querystring) > 0
					or charindex('username', a.querystring) > 0

					-- backslash path traversal (IIS accepts both slashes)
					or charindex('..\', a.querystring) > 0
					or charindex('\..', a.querystring) > 0

					-- ASP.NET / IIS attack code and system paths in the URL (NemesIIS and similar)
					or c.uriStem like '%HttpContext%'
					or c.uriStem like '%System.Environment%'
					or c.uriStem like '%Response.Write%'
					or c.uriStem like '%Shared+Sub%'
					or c.uriStem like '%/Windows/%'
					or c.uriStem like '%WinSxS%'
					or c.uriStem like '%web.config%'
					or c.uriStem like '%(S(%'
					or c.uriStem like '%/.env%'
					or c.uriStem like '%/.git/%'

					or (
						(a.requestStatus = '404' or a.requestStatus like '5%')
						and (
							c.uristem like '%login%'
							or c.uristem like '%/app/%'
							)
						)
					)
				)
		group by b.clientIP
		order by max(dateadd(hour, @nWeblogTimeZoneHourOffset, a.ymd)) desc

	-- ********************************************************************************************************************
	-- ********************************************************************************************************************
	-- URLs so malformed that HTTP.sys rejected them before IIS ran any code (status 400, win32 2148734208). One can
	-- be a broken client; three or more from one address in a day is an attack tool. Last day only, for speed: an
	-- address blocked here stays blocked, since unblocking needs a clean week.

	if object_id('tempdb..#rejectedRequests') is not null
		drop table #rejectedRequests

	select
		b.clientIP as ipAddress,
		count(*) as numAttempts,
		min(dateadd(hour, @nWeblogTimeZoneHourOffset, a.ymd)) as minYMD,
		max(dateadd(hour, @nWeblogTimeZoneHourOffset, a.ymd)) as maxYMD,
		'HTTP.sys rejected ' + convert(varchar(20), count(*)) + ' URLs' as example1,
		max(c.uriStem) as example2
		into #rejectedRequests
		from weblogs.dbo.v_fact_weblogs_all a (nolock)
		join weblogs.dbo.dm_clientIP b (nolock) on a.ukey_clientIP = b.ukey
		join weblogs.dbo.dm_uriStem c (nolock) on a.ukey_uriStem = c.ukey
		where a.ymd >= dateadd(hour, -24 - @nWeblogTimeZoneHourOffset, getDate())
			and a.requestStatus = '400'
			and a.win32Status = '2148734208'
		group by b.clientIP
		having count(*) >= 3

	-- ********************************************************************************************************************
	-- ********************************************************************************************************************
	-- site scanners: no real visitor gets errors on several of our sites within minutes. 4xx on 4 or more different
	-- sites within one 30 minute window. Redirects (3xx) don't count. Last day only, as above.

	if object_id('tempdb..#siteScanners') is not null
		drop table #siteScanners

	select
		x.ipAddress,
		sum(x.numErrors) as numAttempts,
		min(x.minYMD) as minYMD,
		max(x.maxYMD) as maxYMD,
		'4xx on ' + convert(varchar(20), max(x.numSites)) + ' sites in 30 minutes' as example1,
		max(x.exampleURI) as example2
		into #siteScanners
		from (
			select
				b.clientIP as ipAddress,
				datediff(minute, '2000-01-01', a.ymd) / 30 as timeBucket,
				count(distinct a.ukey_site) as numSites,
				count(*) as numErrors,
				min(dateadd(hour, @nWeblogTimeZoneHourOffset, a.ymd)) as minYMD,
				max(dateadd(hour, @nWeblogTimeZoneHourOffset, a.ymd)) as maxYMD,
				max(c.uriStem) as exampleURI
				from weblogs.dbo.v_fact_weblogs_all a (nolock)
				join weblogs.dbo.dm_clientIP b (nolock) on a.ukey_clientIP = b.ukey
				join weblogs.dbo.dm_uriStem c (nolock) on a.ukey_uriStem = c.ukey
				where a.ymd >= dateadd(hour, -24 - @nWeblogTimeZoneHourOffset, getDate())
					and a.requestStatus like '4%'
				group by b.clientIP, datediff(minute, '2000-01-01', a.ymd) / 30
				having count(distinct a.ukey_site) >= 4
			) x
		group by x.ipAddress

	-- ********************************************************************************************************************
	-- ********************************************************************************************************************
	-- impersonated bots: a user agent claiming an operator with a published address list, from an address not on it.
	-- Only checked for operators whose list has loaded, so a failed download can't make the real bot look fake.
	if object_id('tempdb..#impersonators') is not null
		drop table #impersonators

	select
		c.clientIP as ipAddress,
		count(*) as numAttempts,
		min(dateadd(hour, @nWeblogTimeZoneHourOffset, a.ymd)) as minYMD,
		max(dateadd(hour, @nWeblogTimeZoneHourOffset, a.ymd)) as maxYMD,
		'Claims ' + max(b.claimsFamily) + ' from ' + isnull(max(c.networkName), 'an unlisted address') as example1,
		max(b.userAgent) as example2
		into #impersonators
		from weblogs.dbo.v_fact_weblogs_all a (nolock)
		join weblogs.dbo.dm_userAgent b (nolock) on a.ukey_userAgent = b.ukey
			and b.claimsFamily is not null
		join weblogs.dbo.dm_clientIP c (nolock) on a.ukey_clientIP = c.ukey
			and c.classifiedDate is not null
			and isnull(c.ipListFamily, '') <> b.claimsFamily
			and isnull(c.networkType, '') not in ('private', 'allow')
		join weblogs.dbo.dm_ipListSource s (nolock) on s.listFamily = b.claimsFamily
			and s.isEnabled = 1
			and s.category in ('search', 'ai', 'fetcher', 'monitoring')
			and s.lastSuccess is not null
		where a.ymd >= dateadd(week, -3, getDate())
		group by c.clientIP

--select * from #hackattempts where ipAddress like '10.%' or ipAddress like '172.%' or ipAddress like '192.168%'
--select * from #maliciousRequests where ipAddress = '34.1.20.172'
--select * from #useragents where clientIP like '10.%' or clientIP like '172.%' or clientIP like '192.168%'


	-- ********************************************************************************************************************
	-- ********************************************************************************************************************
	-- combine the two

	if object_id('tempdb..#maliciousIPs') is not null
		drop table #maliciousIPs

	-- the new list is built in #maliciousIPs, so a preview can compare it with the current one
	create table #maliciousIPs (ipAddress varchar(100), minYMD dateTime, maxYMD dateTime, example1 varchar(8000), example2 varchar(8000), reason varchar(30), ukey_maliciousIP bigint)

	-- reason: the most recent kind of evidence (ties: the first listed)
	insert into #maliciousIPs (ipAddress, minYMD, maxYMD, example1, example2, reason)
	select ipAddress,
		min(minYMD) as minYMD,
		max(maxYMD) as maxYMD,
		max(example1) as example1,
		max(example2) as example2,
		(select top 1 b.reason from (
			select 1 as n, 'impersonator' as reason, maxYMD from #impersonators where ipAddress = a.ipAddress
			union all select 2, 'malicious-agent', maxYMD from #useragents where clientIP = a.ipAddress
			union all select 3, 'attack-request', maxYMD from #maliciousRequests where ipAddress = a.ipAddress
			union all select 4, 'site-scan', maxYMD from #siteScanners where ipAddress = a.ipAddress
			union all select 5, 'attack-request', maxYMD from #rejectedRequests where ipAddress = a.ipAddress
			union all select 6, 'sql-login', maxYMD from #hackattempts where ipAddress = a.ipAddress
			) b order by b.maxYMD desc, b.n) as reason
		from (
			select ipAddress, minYMD, maxYMD, convert(varchar(8000), null) as example1, convert(varchar(8000), null) as example2
				from #hackattempts
			union
			select ipaddress, minYMD, maxYMD, maxURI, maxQuerystring
				from #maliciousRequests
			union
			select clientIP, minYMD, maxYMD, minAgent, maxAgent
				from #useragents
			union
			select ipAddress, minYMD, maxYMD, example1, example2
				from #impersonators
			union
			select ipAddress, minYMD, maxYMD, example1, example2
				from #rejectedRequests
			union
			select ipAddress, minYMD, maxYMD, example1, example2
				from #siteScanners
			) a
		where weblogs.dbo.fn_ipToBinary(ipAddress) is not null	-- IPv4 and IPv6
		group by ipAddress


	-- ********************************************************************************************************************
	-- ********************************************************************************************************************

	-- never block private addresses, the allow list, or verified bots (Googlebot, Bingbot and the rest, by their
	-- operators' published address lists, refreshed daily by Weblogs.dbo.pr_ipLists_refresh)
	delete
		-- select *
		from #maliciousIPs
		where weblogs.dbo.fn_ipListMatch(weblogs.dbo.fn_ipToBinary(ipAddress), 'private,allow,search,ai,fetcher,monitoring') is not null


	-- ********************************************************************************************************************
	-- ********************************************************************************************************************
	-- swap in the new list, keeping prior list as maliciousIPs_old for the alerts below

	--if object_id('maliciousIPs') is not null
	--begin
	--	if object_id('maliciousIPs_old') is not null
	--		drop table maliciousIPs_old

	--	select * into maliciousIPs_old from maliciousIPs

	--	drop table maliciousIPs
	--	drop table maliciousIPReasons
	--end

	if not exists (select top 1 id from sysobjects where name = 'maliciousIPs')
	begin
		create table maliciousIPs (ymd dateTime default getDate(), ukey bigint identity, ukey_clientIP bigint, ipAddress varchar(100), isMalicious bit default 0, detectedCount int default 0, 
			lastMaliciousYMD dateTime, notMaliciousYMD dateTime, reactivatedYMD dateTime)
		create clustered index ix_maliciousIPs_ukey on maliciousIPs (ukey) with fillfactor = 60
		create index ix_maliciousIPs_ipAddress_ukey on maliciousIPs (ipAddress, ukey) with fillfactor = 60
	end

	if not exists (select top 1 id from sysobjects where name = 'maliciousIPReasons')
	begin
		create table maliciousIPReasons (ymd dateTime default getDate(), ukey bigint identity, ukey_maliciousIP bigint, minYMD dateTime, maxYMD dateTime, example1 varchar(8000), example2 varchar(8000), reason varchar(30))
		create clustered index ix_maliciousIPReasons_ukey on maliciousIPReasons (ukey) with fillfactor = 60
		create index ix_maliciousIPReasons_maliciousIP_ukey on maliciousIPReasons (ukey_maliciousIP, ukey) with fillfactor = 60
	end

	-- add new detected addresses
	insert into maliciousIPs (ipAddress, isMalicious, detectedCount)
	select distinct a.ipAddress, 1, 1
		from #maliciousIPs a
		left outer join maliciousIPs b on a.ipAddress = b.ipAddress
		where b.ipAddress is null

	update #maliciousIPs
		set ukey_maliciousIP = b.ukey
		from #maliciousIPs a
		join maliciousIPs b on a.ipAddress = b.ipAddress

	insert into maliciousIPReasons (ukey_maliciousIP, minYMD, maxYMD, example1, example2, reason)
	select a.ukey_maliciousIP, a.minYMD, a.maxYMD, a.example1, a.example2, a.reason
		from #maliciousIPs a
		left outer join maliciousIPReasons b on a.ukey_maliciousIP = b.ukey_maliciousIP
			and isnull(a.reason, '') = isnull(b.reason, '')
			and isnull(a.minYMD, '') = isnull(b.minYMD, '')
			and isnull(a.maxYMD, '') = isnull(b.maxYMD, '')
			and isnull(a.example1, '') = isnull(b.example1, '')
			and isnull(a.example2, '') = isnull(b.example2, '')
		where b.ukey is null

	update maliciousIPs
		set lastMaliciousYMD = b.maxYMD
		from maliciousIPs a
		join (
			select ukey_maliciousIP, max(maxYMD) as maxYMD
				from maliciousIPReasons
				group by ukey_maliciousIP
			) b on a.ukey = b.ukey_maliciousIP
		where a.lastMaliciousYMD <> b.maxYMD
			or a.lastMaliciousYMD is null

	-- ensure all are tagged with a FK to dm_clientIP
	update maliciousIPs
		set ukey_clientIP = b.ukey
		from maliciousIPs a
		join weblogs.dbo.dm_clientIP b (nolock) on a.ipAddress = b.clientIP
		where a.ukey_clientIP is null

	-- ********************************************************************************************************************
	-- ********************************************************************************************************************
	-- each time we flash the blocked list to the firewall, a rule refresh fires and traffic is dropped for a short period
	-- we want to minimize how often this happens, so we'll restrict clearing of blocks to a specific window of time

	if datepart(hour, getDate()) = 9
		and datepart(minute, getDate()) between 1 and 15
	begin
		-- catch any which have dropped
		-- but only unflag them if it's been at least a week in the doghouse
		-- and only if they have not re-offended
		-- select * from maliciousIPs where isMalicious = 0
		update maliciousIPs
			set isMalicious = 0, notMaliciousYMD = getDate()
			-- select *
			from maliciousIPs a
			left outer join #maliciousIPs b on a.ipAddress = b.ipAddress
			where b.ipAddress is null
				and lastMaliciousYMD < dateadd(week, -1, getDate())
				and isnull(detectedCount, 0) <= 1
				and a.isMalicious = 1
	end

	-- if we've added something to the allow list, let it get unblocked
	update maliciousIPs
		set isMalicious = 0, notMaliciousYMD = getDate()
		-- select *
		from maliciousIPs a
		where a.isMalicious = 1
			and weblogs.dbo.fn_ipListMatch(weblogs.dbo.fn_ipToBinary(a.ipAddress), 'private,allow,search,ai,fetcher,monitoring') is not null


	-- ********************************************************************************************************************
	-- ********************************************************************************************************************

	-- catch any which have been reactivated
	update maliciousIPs
		set isMalicious = 1, detectedCount = detectedCount + 1, reactivatedYMD = getDate()
		from maliciousIPs a
		join #maliciousIPs b on a.ipAddress = b.ipAddress
		where isnull(a.isMalicious, 0) = 0

	-- ********************************************************************************************************************
	-- ********************************************************************************************************************

	update weblogs.dbo.dm_clientIP
		set isBlocked = 1,
			blockReason = c.reason,
			blockedDate = case when isnull(a.isBlocked, 0) = 0 then getDate() else isnull(a.blockedDate, getDate()) end,
			lastBadDate = c.maxYMD
		-- select *
		from weblogs.dbo.dm_clientIP a
		join maliciousIPs b (nolock) on a.clientIP = b.ipAddress
			and b.isMalicious = 1
		join maliciousIPReasons c (nolock) on b.ukey = c.ukey_maliciousIP
			and b.lastMaliciousYMD = c.maxYMD

	update weblogs.dbo.dm_clientIP
		set isBlocked = 0
		-- select *
		from weblogs.dbo.dm_clientIP a
		left outer join maliciousIPs b (nolock) on a.ukey = b.ukey_clientIP
			and b.isMalicious = 1
		where a.isBlocked = 1
			and b.ukey is null

--select * from weblogs.dbo.v_fact_weblogs_all where ukey_clientIP = 12 and ymd >= '2026-10-16'

	-- ********************************************************************************************************************
	-- ********************************************************************************************************************
	-- ********************************************************************************************************************
	-- ********************************************************************************************************************
	-- send alerts - newly added

	declare @nRowCount int

	set @nRowCount = (select count(*) from maliciousIPs (nolock) a where ymd >= @dRunStart)

	if @nRowCount > 20
	begin
		set @cSubject = convert(varchar(20), @nRowCount) + ' IPs Blocked @ ' + convert(varchar(20), getDate(), 120)
		set @cBody = ''

		select @cBody = @cBody + a.ipAddress + '<br>'
			from (
				select top 1000 a.ipAddress
					from maliciousIPs a (nolock)
					where ymd >= @dRunStart
					order by a.ipAddress
				) a

		insert into notification.dbo.notificationLog_stage (serverName, severity, subject, message) values (@@servername, 3, @cSubject, left(@cBody, 8000))
	end
	else
	begin
		insert into notification.dbo.notificationLog_stage (serverName, severity, subject, message)
		select @@servername, 3,
			'IP Blocked: ' + a.ipAddress,
			'IP Blocked: ' + a.ipAddress + '<br>' +
				'Min YMD: ' + convert(varchar(20), b.minYMD, 120) + '<br>' +
				'Max YMD: ' + convert(varchar(20), b.maxYMD, 120) + '<br>' +
				'Reason: ' + isnull(b.reason, '') + '<br>' +
				'Example1: ' + isnull(b.example1, '') + '<br>' +
				'Example2: ' + isnull(b.example2, '')
			from maliciousIPs a (nolock)
			join maliciousIPReasons b (nolock) on a.ukey = b.ukey_maliciousIP
				and b.maxYMD = a.lastMaliciousYMD
			where a.ymd >= @dRunStart
	end

	-- ********************************************************************************************************************
	-- ********************************************************************************************************************
	-- send alerts - dropped, no longer malicious

	set @nRowCount = (select count(*) from maliciousIPs (nolock) a where notMaliciousYMD >= @dRunStart and a.notMaliciousYMD is not null)

	if @nRowCount > 20
	begin
		set @cSubject = convert(varchar(20), @nRowCount) + ' IPs UN-Blocked @ ' + convert(varchar(20), getDate(), 120)
		set @cBody = ''

		select @cBody = @cBody + a.ipAddress + '<br>'
			from (
				select top 1000 a.ipAddress
					from maliciousIPs a (nolock)
					where notMaliciousYMD >= @dRunStart
						and a.notMaliciousYMD is not null
					order by a.ipAddress
				) a

		insert into notification.dbo.notificationLog_stage (serverName, severity, subject, message) values (@@servername, 3, @cSubject, left(@cBody, 8000))
	end
	else
	begin
		insert into notification.dbo.notificationLog_stage (serverName, severity, subject, message)
		select @@servername, 3,
			'IP UN-Blocked: ' + a.ipAddress,
			'IP UN-Blocked: ' + a.ipAddress + '<br>' +
				'Min YMD: ' + convert(varchar(20), b.minYMD, 120) + '<br>' +
				'Max YMD: ' + convert(varchar(20), b.maxYMD, 120) + '<br>' +
				'Reason: ' + isnull(b.reason, '') + '<br>' +
				'Example1: ' + isnull(b.example1, '') + '<br>' +
				'Example2: ' + isnull(b.example2, '')
			from maliciousIPs a (nolock)
			join maliciousIPReasons b (nolock) on a.ukey = b.ukey_maliciousIP
				and b.maxYMD = a.lastMaliciousYMD
			where a.notMaliciousYMD >= @dRunStart
				and a.notMaliciousYMD is not null
	end

	-- ********************************************************************************************************************
	-- ********************************************************************************************************************
	-- send alerts - reactivated, malicious again

	set @nRowCount = (select count(*) from maliciousIPs (nolock) a where reactivatedYMD >= @dRunStart and a.reactivatedYMD is not null)

	if @nRowCount > 20
	begin
		set @cSubject = convert(varchar(20), @nRowCount) + ' IPs RE-Blocked @ ' + convert(varchar(20), getDate(), 120)
		set @cBody = ''

		select @cBody = @cBody + a.ipAddress + '<br>'
			from (
				select top 1000 a.ipAddress
					from maliciousIPs a (nolock)
					where reactivatedYMD >= @dRunStart
						and a.reactivatedYMD is not null
					order by a.ipAddress
				) a

		insert into notification.dbo.notificationLog_stage (serverName, severity, subject, message) values (@@servername, 3, @cSubject, left(@cBody, 8000))
	end
	else
	begin
		insert into notification.dbo.notificationLog_stage (serverName, severity, subject, message)
		select @@servername, 3,
			'IP RE-Blocked: ' + a.ipAddress,
			'IP RE-Blocked: ' + a.ipAddress + '<br>' +
				'Min YMD: ' + convert(varchar(20), b.minYMD, 120) + '<br>' +
				'Max YMD: ' + convert(varchar(20), b.maxYMD, 120) + '<br>' +
				'Reason: ' + isnull(b.reason, '') + '<br>' +
				'Example1: ' + isnull(b.example1, '') + '<br>' +
				'Example2: ' + isnull(b.example2, '')
			from maliciousIPs a (nolock)
			join maliciousIPReasons b (nolock) on a.ukey = b.ukey_maliciousIP
				and b.maxYMD = a.lastMaliciousYMD
			where a.reactivatedYMD >= @dRunStart
				and a.reactivatedYMD is not null
	end


	-- select top 1000 * from notificationLog where subject like 'ip blocked%' order by ymd desc

--	-- ********************************************************************************************************************
--	-- ********************************************************************************************************************
--	-- Setup

--	create table #output (wideString varchar(max), ukey int identity)
--	create clustered index ix_output_ukey on #output (ukey) with fillfactor = 60

--	-- ********************************************************************************************************************
--	-- ********************************************************************************************************************
--	-- create a file to be read by PFBlocker

--	set @cSQLString = 'bcp "select distinct ipAddress from notification.dbo.maliciousIPs order by ipAddress" queryout "\\web02\wwwroot_sqlbeat\blocklist_malicious.txt" -c -T -r \n'

--	truncate table #output
--	insert into #output (wideString)
--	exec master..xp_cmdshell @cSQLString

--	if (select count(*) from #output where widestring like '%error%') > 0
--	begin
--		select * from #output

--		set @cSubject = 'pr_maintainIPBlockList - Error writing block list @ ' + convert(varchar(20), getDate(), 120)
--		set @cBody = ''

--		select @cBody = @cBody + wideString + '<br>'
--			from #output
--			where wideString is not null
--				and wideString <> ''
----			where wideString like '%error%'

--		insert into notification.dbo.notificationLog_stage (serverName, severity, subject, message) values (@@servername, 2, @cSubject, @cBody)
--		print @cSubject
--		print @cBody
--	end

--	-- ********************************************************************************************************************
--	-- ********************************************************************************************************************
--	-- initiate a refresh of PFBlocker

	--declare @cScriptPath varchar(2000)

	--if not exists (select top 1 ukey from notification.dbo.dm_settings where settingName = 'shared folder')
	--	insert into notification.dbo.dm_settings (settingName, settingValue) values ('shared folder', 'C:\SHARED\')

	--set @cScriptPath = (select top 1 settingValue from notification.dbo.dm_settings where settingName = 'shared folder')

	--if right(@cScriptPath, 1) <> '\'
	--	set @cScriptPath = @cScriptPath + '\'

--	set @cSQLString = 'powershell -file ' + @cScriptPath + 'pfsense_pfblocker_refresh_pf03.ps1'

--	truncate table #output
--	insert into #output (wideString)
--	exec master..xp_cmdshell @cSQLString

--	if not exists (select top 1 widestring from #output where widestring = 'pfBlocker successfully updated')
--	--(select count(*) from #output where widestring like '%pfBlockerNG already running%') = 0
--	--	and (select count(*) from #output where widestring like '%pfBlocker successfully updated%') = 0
--	--	and (select count(*) from #output where widestring like '%has timed out%') = 0
--	begin
--		set @cSubject = 'pr_maintainIPBlockList - Error triggering PFBlockerNG refresh @ ' + convert(varchar(20), getDate(), 120)
--		set @cBody = ''

--		select @cBody = @cBody + wideString + '<br>'
--			from #output
--			where wideString is not null
----			where wideString like '%error%'

--		insert into notification.dbo.notificationLog_stage (serverName, severity, subject, message) values (@@servername, 3, @cSubject, @cBody)
--		print @cSubject
--		print @cBody
--	end

	--drop table #output

--	select * from maliciousIPs where ipAddress in ('99.116.182.177', '97.81.66.55', '99.146.23.44', '172.11.249.190')

end
