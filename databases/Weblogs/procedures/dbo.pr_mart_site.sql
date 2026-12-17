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
