/****** Object:  StoredProcedure [dbo].[pr_maintainIPBlockList]    Script Date: 11/6/2026 9:52:52 AM ******/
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
-- exec pr_maintainIPBlockList @bPreview = 1	-- changes nothing: lists the addresses that would be
--                                              -- newly blocked, stay blocked, or leave the list
-- ================================================================================================
CREATE procedure [dbo].[pr_maintainIPBlockList] (@bPreview bit = 0)
as
begin
	-- return

	declare @cSQLString nvarchar(4000)
	declare @cSubject varchar(500)
	declare @cBody varchar(max)
	declare @cMissingLists varchar(4000)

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
		if @bPreview = 1
			select 'WARNING: a real run would stop here and change nothing, because these verified bot lists are missing or stale. '
				+ 'Run exec Weblogs.dbo.pr_ipLists_refresh, or disable a list you don''t need. Addresses on them are NOT exempt in this preview.' as warning,
				@cMissingLists as lists
		else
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
	end

	-- ********************************************************************************************************************
	-- ********************************************************************************************************************
	-- Malicious UserAgents

	-- (in a preview these count as malicious below, without being marked)
	if @bPreview = 0
	update weblogs.dbo.dm_useragent
		set isMalicious = 1
		where isMalicious = 0
			and (
				left(userAgent, 1) in ('''')
				or userAgent like '% union %'
				)

	if object_id('tempdb..#useragents') is not null
		drop table #useragents

	-- select * from #useragents
	select
		c.clientIP,
		count(*) as numRequests,
		min(d.uriStem + case when isnull(a.querystring, '') <> '-' then isnull('?' + a.querystring, '') else '' end) as ex1,
		max(d.uriStem + case when isnull(a.querystring, '') <> '-' then isnull('?' + a.querystring, '') else '' end) as ex2,
		min(a.ymd) as minYMD,
		max(a.ymd) as maxYMD,
		min(b.userAgent) as minAgent,
		max(b.userAgent) as maxAgent
		into #useragents
		-- select *
		from weblogs.dbo.v_fact_weblogs_all a (nolock)
		join weblogs.dbo.dm_useragent b (nolock) on a.ukey_userAgent = b.ukey
			and (b.isMalicious = 1
				or (@bPreview = 1 and (left(b.userAgent, 1) in ('''') or b.userAgent like '% union %')))
		join weblogs.dbo.dm_clientIP c (nolock) on a.ukey_clientIP = c.ukey
		join weblogs.dbo.dm_uristem d (nolock) on a.ukey_uriStem = d.ukey
		where ymd >= dateadd(week, -3, getDate())
		group by c.clientIP
		order by max(ymd) desc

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
	-- catalog all requested pages

	--if object_id('tempdb..#maliciousURIStems') is not null
	--	drop table #maliciousURIStems

	--select distinct ukey_uriStem, ukey_site, convert(bit, 1) as isMalicious
	--	into #maliciousURIStems
	--	from weblogs.dbo.v_fact_weblogs_all a (nolock)
	--	where a.ymd >= dateadd(week, -3, getDate())

	-- ********************************************************************************************************************
	-- ********************************************************************************************************************

--	if object_id('tempdb..#filesToImport') is not null
--		drop table #filesToImport

--	create table #filesToImport (ukey int identity, dirString varchar(500), fileName varchar(500), directory varchar(500), filePath varchar(500), fileDate dateTime, fileSize bigint, dirGUID uniqueIdentifier)
--	create clustered index ix_tmp_filesToImport_ukey on #filesToImport (ukey) with fillfactor = 60

--	exec weblogs.dbo.pr_recurseDirectories '\\web02\c$\inetpub'

--	delete from #filesToImport where not directory like '%wwwroot%'
--	delete from #filesToImport where fileName like '%.config'
--	delete from #filesToImport where fileName like '%.vb'
--	delete from #filesToImport where fileName like '%.cs'
--	delete from #filesToImport where fileName like '%.cache'
--	delete from #filesToImport where fileName like '%.dll'
--	delete from #filesToImport where fileName like '%.pdb'
--	delete from #filesToImport where fileName like '%.log'
--	delete from #filesToImport where fileName like '%.json'
--	delete from #filesToImport where fileName like '%.sln'
--	delete from #filesToImport where fileName like '%.lst'
--	delete from #filesToImport where fileName like '%csproj%'
--	delete from #filesToImport where fileName like '%.master'
--	delete from #filesToImport where fileName like '%.editorconfig'
--	delete from #filesToImport where fileName in ('apphost.exe')
--	delete from #filesToImport where fileSize = 0

--	delete from #filesToImport where fileName is null

--	--select replace(replace(filePath, '\\web02\c$\inetpub', ''), '\', '/'), * from #filesToImport

--	update #maliciousURIStems
--		set isMalicious = 0
--		from #maliciousURIStems a
--		join weblogs.dbo.dm_uriStem b (nolock) on a.ukey_uristem = b.ukey
--		join #filesToImport c on b.uriStem = replace(replace(replace(replace(replace(replace(replace(replace(replace(
--			c.filePath, '\\web02\c$\inetpub\wwwroot_triplethreatsoftware\', '/'),
--			'\\web02\c$\inetpub\wwwroot_simpledance\', '/'),
--			'\\web02\c$\inetpub\wwwroot_sqlbeat\', '/'),
--			'\\web02\c$\inetpub\wwwroot_sqlbeat_api\', '/'),
--			'\\web02\c$\inetpub\wwwroot_sqlfed\', '/'),
--			'\\web02\c$\inetpub\wwwroot_sqlbeatdev\', '/'),
--			'\\web02\c$\inetpub\wwwroot_shopdap\', '/'),
--			'\\web02\c$\inetpub\wwwroot_itchycody\', '/'),
--			'\', '/')
--		join weblogs.dbo.dm_sites d (nolock) on a.ukey_site = d.ukey
--		where (filePath like '\\web02\c$\inetpub\wwwroot\%' and d.webserverservice = 'w3svc1')
--			or (filePath like '\\web02\c$\inetpub\wwwroot_triplethreatsoftware\%' and d.webserverservice = 'w3svc2')
--			or (filePath like '\\web02\c$\inetpub\wwwroot_simpledance\%' and d.webserverservice = 'w3svc3')
--			or (filePath like '\\web02\c$\inetpub\wwwroot_sqlbeat\%' and d.webserverservice = 'w3svc4')
--			--or (filePath like '\\web02\c$\inetpub\wwwroot_\%' and d.webserverservice = 'w3svc5')
--			--or (filePath like '\\web02\c$\inetpub\wwwroot_\%' and d.webserverservice = 'w3svc6')
--			or (filePath like '\\web02\c$\inetpub\wwwroot_sqlbeat_api\%' and d.webserverservice = 'w3svc7')
--			or (filePath like '\\web02\c$\inetpub\wwwroot_sqlfed\%' and d.webserverservice = 'w3svc8')
--			or (filePath like '\\web02\c$\inetpub\wwwroot_sqlbeatdev\%' and d.webserverservice = 'w3svc9')
--			--or (filePath like '\\web02\c$\inetpub\wwwroot_\%' and d.webserverservice = 'w3svc10')
--			or (filePath like '\\web02\c$\inetpub\wwwroot_shopdap\%' and d.webserverservice = 'w3svc11')
--			--or (filePath like '\\web02\c$\inetpub\wwwroot_\%' and d.webserverservice = 'w3svc12')
--			or (filePath like '\\web02\c$\inetpub\wwwroot_itchycody\%' and d.webserverservice = 'w3svc13')

--	update #maliciousURIStems
--		set isMalicious = 0
--		from #maliciousURIStems a
--		join weblogs.dbo.dm_uriStem b (nolock) on a.ukey_uristem = b.ukey
--		where uriStem = '/'
--			or uriStem like '/.well-known/%'
--			or uriStem like '%.png'
--			or uriStem like '%.jpg'
--			or uriStem like '%.gif'
--			or uriStem like '%.pdf'
--			or uriStem like '%.ico'
--			or (uriStem like '/products/%' and ukey_site = 10)
--			or uriStem in ('/about-studio-manager-backup-and-networking.aspx', '/about-studio-manager-classes.aspx', '/about-studio-manager-inventory.aspx',  '/about-studio-manager-reporting.aspx',
--					'/about-studio-manager-sessions.aspx', '/about-studio-manager-students-and-families.aspx', '/about-studio-manager-vendors-and-costumes.aspx', '/about-studio-manager.aspx',
--					'/aboutus.aspx', '/robots.txt', '/webresource.axd', '/ScriptResource.axd', '/sitemap.xml', '/index.html', '/index.htm', '/default.aspx', '/sitemap.txt', '/sitemap', '/news.html',
--					'/ads.txt', '/sql-server-database-monitoring/user-defined-alerts-and-dashboards.aspx', '/styles.css', '/faq.aspx', '/sitemaps.xml', '/services.html', '/blog.html',
--					'/sql-server-database-monitoring/sql-monitoring.aspx', '/newuser.aspx', '/ER.html', '/basicRC.html', '/apple-app-site-association', '/login.aspx', '/sitemap_index.xml')

----	select uriStem, count(distinct ukey_site) as numSites
----		from #maliciousURIStems a
----		join weblogs.dbo.dm_uristem b on a.ukey_uristem = b.ukey
----		where isMalicious = 1
------			and uristem = '/assets/favicon.png'
----		group by uriStem
----		order by uriStem

	-- ********************************************************************************************************************
	-- ********************************************************************************************************************
	-- malicious weblog requests

	if object_id('tempdb..#maliciousrequests') is not null
		drop table #maliciousrequests

	select
		b.clientIP as ipAddress,
		count(*) as numAttempts,
		min(ymd) as minYMD,
		max(ymd) as maxYMD,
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
					or charindex('function', a.querystring) > 0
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
		order by max(ymd) desc

	-- ********************************************************************************************************************
	-- ********************************************************************************************************************
	-- impersonated bots: a user agent claiming an operator with a published address list, from an address not on it.
	-- Only checked for operators whose list has loaded, so a failed download can't make the real bot look fake.
	if object_id('tempdb..#impersonators') is not null
		drop table #impersonators

	select
		c.clientIP as ipAddress,
		count(*) as numAttempts,
		min(a.ymd) as minYMD,
		max(a.ymd) as maxYMD,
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
		where a.ymd >= dateadd(week, -3, getDate())
			and exists (
				select 1 from weblogs.dbo.dm_ipListSource s (nolock)
					where s.listFamily = b.claimsFamily
						and s.isEnabled = 1
						and s.category in ('search', 'ai', 'fetcher', 'monitoring')
						and s.lastSuccess is not null)
		group by c.clientIP

--select * from #hackattempts where ipAddress like '10.%' or ipAddress like '172.%' or ipAddress like '192.168%'
--select * from #maliciousRequests where ipAddress = '34.1.20.172'
--select * from #useragents where clientIP like '10.%' or clientIP like '172.%' or clientIP like '192.168%'


	-- ********************************************************************************************************************
	-- ********************************************************************************************************************
	-- combine the two

	-- the new list is built in #maliciousIPs, so a preview can compare it with the current one
	create table #maliciousIPs (ipAddress varchar(100), minYMD dateTime, maxYMD dateTime, example1 varchar(8000), example2 varchar(8000), reason varchar(30))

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
	-- preview: compare with the current list and stop. Nothing is written.

	if @bPreview = 1
	begin
		if object_id('maliciousIPs') is null	-- the first run: everything is new
		begin
			select 'newly blocked' as change, n.ipAddress, n.reason, n.minYMD, n.maxYMD, n.example1, n.example2,
					c.networkType, c.networkName, c.asn, c.isBlocked as isBlocked_now, c.blockReason as blockReason_now
				from #maliciousIPs n
				left join weblogs.dbo.dm_clientIP c (nolock) on c.clientIP = n.ipAddress
				order by n.reason, n.maxYMD desc
			print 'Preview only, nothing changed.'
			return
		end

		select x.change, x.ipAddress, x.reason, x.minYMD, x.maxYMD, x.example1, x.example2,
				c.networkType, c.networkName, c.asn, c.isBlocked as isBlocked_now, c.blockReason as blockReason_now
			from (
				select case when o.ipAddress is null then 'newly blocked' else 'still blocked' end as change,
						n.ipAddress, n.reason, n.minYMD, n.maxYMD, n.example1, n.example2
					from #maliciousIPs n
					left join maliciousIPs o (nolock) on o.ipAddress = n.ipAddress
				union all
				select 'leaves the list', o.ipAddress, o.reason, o.minYMD, o.maxYMD, o.example1, o.example2
					from maliciousIPs o (nolock)
					where not exists (select 1 from #maliciousIPs n where n.ipAddress = o.ipAddress)
				) x
			left join weblogs.dbo.dm_clientIP c (nolock) on c.clientIP = x.ipAddress
			order by case x.change when 'newly blocked' then 1 when 'leaves the list' then 2 else 3 end, x.reason, x.maxYMD desc

		print 'Preview only, nothing changed.'
		return
	end

	-- ********************************************************************************************************************
	-- ********************************************************************************************************************
	-- swap in the new list, keeping yesterday's as maliciousIPs_old for the alerts below

	if object_id('maliciousIPs') is not null
	begin
		if object_id('maliciousIPs_old') is not null
			drop table maliciousIPs_old

		select * into maliciousIPs_old from maliciousIPs (nolock)

		drop table maliciousIPs
	end

	create table maliciousIPs (ipAddress varchar(100), minYMD dateTime, maxYMD dateTime, example1 varchar(8000), example2 varchar(8000), reason varchar(30))

	insert into maliciousIPs (ipAddress, minYMD, maxYMD, example1, example2, reason)
	select ipAddress, minYMD, maxYMD, example1, example2, reason
		from #maliciousIPs

	-- ********************************************************************************************************************
	-- ********************************************************************************************************************

	update weblogs.dbo.dm_clientIP
		set isBlocked = 1,
			blockReason = b.reason,
			blockedDate = case when isnull(a.isBlocked, 0) = 0 then getDate() else isnull(a.blockedDate, getDate()) end,
			lastBadDate = b.maxYMD
		from weblogs.dbo.dm_clientIP a
		join maliciousIPs b (nolock) on a.clientIP = b.ipAddress

	-- ********************************************************************************************************************
	-- ********************************************************************************************************************
	-- send alerts

	if object_id('maliciousIPs_old') is not null
	begin
		declare @nRowCount int

		set @nRowCount = (
			select count(*)
				from maliciousIPs a (nolock)
				left outer join maliciousIPs_old b (nolock) on a.ipAddress = b.ipAddress
				where b.ipAddress is null
			)

		if @nRowCount > 10
		begin
			set @cSubject = convert(varchar(20), @nRowCount) + ' IPs Blocked @ ' + convert(varchar(20), getDate(), 120)
			set @cBody = ''

			select @cBody = @cBody + a.ipAddress + '<br>'
				from (
					select top 1000 a.ipAddress
						from maliciousIPs a (nolock)
						left outer join maliciousIPs_old b (nolock) on a.ipAddress = b.ipAddress
						where b.ipAddress is null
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
					'Min YMD: ' + convert(varchar(20), a.minYMD, 120) + '<br>' +
					'Max YMD: ' + convert(varchar(20), a.maxYMD, 120) + '<br>' +
					'Reason: ' + isnull(a.reason, '') + '<br>' +
					'Example1: ' + isnull(a.example1, '') + '<br>' +
					'Example2: ' + isnull(a.example2, '')
				from maliciousIPs a (nolock)
				left outer join maliciousIPs_old b (nolock) on a.ipAddress = b.ipAddress
				where b.ipAddress is null
		end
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
