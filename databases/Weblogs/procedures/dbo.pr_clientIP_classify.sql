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
