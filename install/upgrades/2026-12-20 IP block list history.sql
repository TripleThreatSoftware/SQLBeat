-- ================================================================================================
-- SQLBeat upgrade, December 2026: IP block list history
--
-- For an existing SQLBeat installation. Safe to run more than once. Run it in SSMS or with sqlcmd.
--
-- pr_maintainIPBlockList now keeps a history instead of rebuilding its list every run:
--   maliciousIPs        every address ever caught; isMalicious = 1 for the ones blocked now
--   maliciousIPReasons  the evidence, one row per episode
-- Every change to the list makes the firewall reload its rules and drop traffic for a moment, so
-- addresses are unblocked only from 9:01 to 9:15am, after a clean week, and only if caught once.
-- Weblog times are UTC (IIS writes GMT); the procedure now allows for that.
--
-- IMPORTANT: whatever feeds the firewall must now read only rows with isMalicious = 1:
--   select ipAddress from Notification.dbo.maliciousIPs where isMalicious = 1
-- The procedure's @bPreview option is gone.
--
-- Also adds user agent rules for more scanners and for attacks carried in the user agent itself
-- (SQL injection, Log4Shell, Shellshock, path traversal, PHP and script injection). To see what
-- they would flag before this runs: load the new pr_botDetection_seed, exec it, then
--   exec Weblogs.dbo.pr_userAgents_reclassify @bPreview = 1
-- ================================================================================================
USE [Notification]
GO

-- the old maliciousIPs (the current list only) becomes the start of the history
IF OBJECT_ID(N'dbo.maliciousIPs', N'U') IS NOT NULL AND COL_LENGTH(N'dbo.maliciousIPs', N'isMalicious') IS NULL
BEGIN
	EXEC sp_rename N'dbo.maliciousIPs', N'maliciousIPs_pre20261220'
END
GO
IF OBJECT_ID(N'dbo.maliciousIPs_old', N'U') IS NOT NULL
	DROP TABLE dbo.maliciousIPs_old
GO
IF OBJECT_ID(N'dbo.maliciousIPs', N'U') IS NULL
BEGIN
	CREATE TABLE [dbo].[maliciousIPs](
		[ymd] [datetime] NULL DEFAULT (getdate()),
		[ukey] [bigint] IDENTITY(1,1) NOT NULL,
		[ukey_clientIP] [bigint] NULL,
		[ipAddress] [varchar](100) NULL,
		[isMalicious] [bit] NULL DEFAULT ((0)),
		[detectedCount] [int] NULL DEFAULT ((0)),
		[lastMaliciousYMD] [datetime] NULL,
		[notMaliciousYMD] [datetime] NULL,
		[reactivatedYMD] [datetime] NULL
	) ON [PRIMARY]
	CREATE CLUSTERED INDEX [ix_maliciousIPs_ukey] ON [dbo].[maliciousIPs] ([ukey]) WITH (FILLFACTOR = 60)
	CREATE NONCLUSTERED INDEX [ix_maliciousIPs_ipAddress_ukey] ON [dbo].[maliciousIPs] ([ipAddress], [ukey]) WITH (FILLFACTOR = 60)
END
GO
IF OBJECT_ID(N'dbo.maliciousIPReasons', N'U') IS NULL
BEGIN
	CREATE TABLE [dbo].[maliciousIPReasons](
		[ymd] [datetime] NULL DEFAULT (getdate()),
		[ukey] [bigint] IDENTITY(1,1) NOT NULL,
		[ukey_maliciousIP] [bigint] NULL,
		[minYMD] [datetime] NULL,
		[maxYMD] [datetime] NULL,
		[example1] [varchar](8000) NULL,
		[example2] [varchar](8000) NULL,
		[reason] [varchar](30) NULL
	) ON [PRIMARY]
	CREATE CLUSTERED INDEX [ix_maliciousIPReasons_ukey] ON [dbo].[maliciousIPReasons] ([ukey]) WITH (FILLFACTOR = 60)
	CREATE NONCLUSTERED INDEX [ix_maliciousIPReasons_maliciousIP_ukey] ON [dbo].[maliciousIPReasons] ([ukey_maliciousIP], [ukey]) WITH (FILLFACTOR = 60)
END
GO
IF OBJECT_ID(N'dbo.maliciousIPs_pre20261220', N'U') IS NOT NULL
BEGIN
	INSERT INTO dbo.maliciousIPs (ipAddress, isMalicious, detectedCount, lastMaliciousYMD)
	SELECT o.ipAddress, 1, 1, MAX(o.maxYMD)
		FROM dbo.maliciousIPs_pre20261220 o (NOLOCK)
		WHERE NOT EXISTS (SELECT 1 FROM dbo.maliciousIPs m (NOLOCK) WHERE m.ipAddress = o.ipAddress)
		GROUP BY o.ipAddress

	INSERT INTO dbo.maliciousIPReasons (ukey_maliciousIP, minYMD, maxYMD, example1, example2, reason)
	SELECT m.ukey, o.minYMD, o.maxYMD, o.example1, o.example2, o.reason
		FROM dbo.maliciousIPs_pre20261220 o (NOLOCK)
		JOIN dbo.maliciousIPs m (NOLOCK) ON m.ipAddress = o.ipAddress
		WHERE NOT EXISTS (SELECT 1 FROM dbo.maliciousIPReasons r (NOLOCK) WHERE r.ukey_maliciousIP = m.ukey)

	DROP TABLE dbo.maliciousIPs_pre20261220
END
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
--   attack-request   requests for attack paths (.php, wp-, cgi-bin, ../ ...)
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
			union all select 4, 'sql-login', maxYMD from #hackattempts where ipAddress = a.ipAddress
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

GO

-- new user agent rules: scanners and attacks in the user agent
USE [Weblogs]
GO
IF OBJECT_ID(N'dbo.pr_botDetection_seed', N'P') IS NOT NULL
	DROP PROCEDURE dbo.pr_botDetection_seed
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

GO
exec dbo.pr_botDetection_seed
GO
exec dbo.pr_userAgents_reclassify
GO
