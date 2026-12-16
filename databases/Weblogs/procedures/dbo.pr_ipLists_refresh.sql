-- ================================================================================================
-- Weblogs.dbo.pr_ipLists_refresh
--
-- Downloads the published IP lists in dm_ipListSource that are due (lastSuccess older than
-- refreshHours), and loads them: CIDR lists into dm_ipListRange (then dm_ipListRangeMerged),
-- the IPtoASN database into dm_asnRange. Run daily by the "Monitor - Weblogs - Bot Detection"
-- job.
--
-- Each list is fetched by Get-IPList.ps1 in the 'Shared Folder Local Path' folder, through
-- xp_cmdshell, and written to an iplists subfolder there for BULK INSERT. The SQL Server
-- machine needs outbound HTTPS to the list URLs.
--
-- A list that fails to download or comes back empty keeps its previous ranges; the error is in
-- dm_ipListSource.lastStatus. Lists that have not refreshed for 7 days raise a notification.
--
-- exec pr_ipLists_refresh                      -- the lists that are due
-- exec pr_ipLists_refresh @bForce = 1          -- all of them, now
-- exec pr_ipLists_refresh 'Bing', @bForce = 1  -- one list
-- select listName, lastSuccess, lastCount, lastStatus from dm_ipListSource order by matchOrder, listName
-- ================================================================================================
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE procedure [dbo].[pr_ipLists_refresh] (@cListName varchar(100) = NULL, @bForce bit = 0)
as
begin
	set nocount on

	declare @nUkey int = 0, @cThisList varchar(100), @cUrl varchar(1000), @cFormat varchar(20), @cFilter varchar(100)
	declare @nRefreshHours int, @dLastSuccess datetime
	declare @cFolder varchar(500), @cScript varchar(600), @cOutFile varchar(600)
	declare @cCommand varchar(4000), @cResult nvarchar(4000), @cSQLString nvarchar(2000), @nRows int
	declare @cSubject varchar(500), @cBody varchar(8000)

	set @cFolder = (select top 1 settingValue from notification.dbo.dm_settings (nolock) where settingName = 'Shared Folder Local Path' order by ukey desc)
	if isnull(@cFolder, '') = ''
	begin
		raiserror('The ''Shared Folder Local Path'' setting is missing from Notification.dbo.dm_settings.', 16, 1)
		return 1
	end
	if right(@cFolder, 1) <> '\'
		set @cFolder = @cFolder + '\'
	set @cScript = @cFolder + 'Get-IPList.ps1'

	create table #output (outputLine nvarchar(4000))
	create table #ranges (cidr varchar(60), ipVersion tinyint, rangeStartHex char(32), rangeEndHex char(32))
	create table #asn (rangeStartHex char(32), rangeEndHex char(32), asn varchar(20), countryCode varchar(10), asnDescription nvarchar(400))

	while exists (
		select 1 from dm_ipListSource (nolock)
			where ukey > @nUkey and isEnabled = 1 and format <> 'manual' and isnull(url, '') <> ''
				and (@cListName is null or listName = @cListName))
	begin
		select top 1
			@nUkey = ukey, @cThisList = listName, @cUrl = url, @cFormat = format, @cFilter = listFilter,
			@nRefreshHours = refreshHours, @dLastSuccess = lastSuccess
			from dm_ipListSource (nolock)
			where ukey > @nUkey and isEnabled = 1 and format <> 'manual' and isnull(url, '') <> ''
				and (@cListName is null or listName = @cListName)
			order by ukey

		if isnull(@bForce, 0) = 0 and @dLastSuccess > dateadd(hour, -@nRefreshHours, getdate())
			continue

		update dm_ipListSource set lastAttempt = getdate() where ukey = @nUkey

		-- download and convert
		set @cOutFile = @cFolder + 'iplists\list_' + convert(varchar(10), @nUkey) + '.tsv'
		set @cCommand = 'powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + @cScript + '"'
			+ ' -Url "' + @cUrl + '" -Format ' + @cFormat + ' -OutFile "' + @cOutFile + '"'
			+ case when isnull(@cFilter, '') <> '' then ' -Filter "' + @cFilter + '"' else '' end

		truncate table #output
		insert into #output (outputLine)
		exec master..xp_cmdshell @cCommand

		set @cResult = (select top 1 outputLine from #output where outputLine like 'OK %' or outputLine like 'ERROR%')
		if @cResult is null
		begin
			set @cResult = N''
			select @cResult = left(@cResult + ' ' + outputLine, 4000) from #output where outputLine is not null
			set @cResult = N'ERROR ' + ltrim(@cResult)
		end

		if @cResult not like 'OK %'
		begin
			update dm_ipListSource set lastStatus = left(@cResult, 1000) where ukey = @nUkey
			continue
		end

		-- load
		begin try
			if @cFormat = 'iptoasn'
			begin
				truncate table #asn
				set @cSQLString = N'bulk insert #asn from ''' + @cOutFile + N''' with (fieldterminator = ''\t'', rowterminator = ''0x0a'', codepage = ''65001'', tablock)'
				exec sp_executesql @cSQLString

				set @nRows = (select count(*) from #asn)
				if @nRows < 50000
					raiserror('Only %d rows in the IP-to-ASN file; keeping the previous data.', 16, 1, @nRows)

				begin transaction
				truncate table dm_asnRange
				insert into dm_asnRange (rangeStart, rangeEnd, asn, countryCode, asnDescription)
				select convert(binary(16), rangeStartHex, 2), max(convert(binary(16), rangeEndHex, 2)),
						max(case when asn <> '' and asn not like '%[^0-9]%' and len(asn) <= 9 then convert(int, asn) else 0 end), max(countryCode), max(left(asnDescription, 400))
					from #asn
					where rangeStartHex like replicate('[0-9A-F]', 32) and rangeEndHex like replicate('[0-9A-F]', 32)
					group by convert(binary(16), rangeStartHex, 2)
				commit transaction
			end
			else
			begin
				truncate table #ranges
				set @cSQLString = N'bulk insert #ranges from ''' + @cOutFile + N''' with (fieldterminator = ''\t'', rowterminator = ''0x0a'', codepage = ''65001'', tablock)'
				exec sp_executesql @cSQLString

				delete from #ranges
					where cidr is null
						or not (rangeStartHex like replicate('[0-9A-F]', 32) and rangeEndHex like replicate('[0-9A-F]', 32))

				set @nRows = (select count(distinct cidr) from #ranges)
				if @nRows = 0
					raiserror('No valid ranges in the downloaded list; keeping the previous ranges.', 16, 1)

				begin transaction

				delete r
					from dm_ipListRange r
					where r.ukey_source = @nUkey
						and not exists (select 1 from #ranges n where n.cidr = r.cidr)

				update r
					set lastSeen = getdate()
					from dm_ipListRange r
					where r.ukey_source = @nUkey
						and exists (select 1 from #ranges n where n.cidr = r.cidr)

				insert into dm_ipListRange (ukey_source, cidr, ipVersion, rangeStart, rangeEnd)
				select @nUkey, n.cidr, max(n.ipVersion), convert(binary(16), max(n.rangeStartHex), 2), convert(binary(16), max(n.rangeEndHex), 2)
					from #ranges n
					where not exists (select 1 from dm_ipListRange r (nolock) where r.ukey_source = @nUkey and r.cidr = n.cidr)
					group by n.cidr

				commit transaction

				exec pr_ipLists_merge @nUkey
			end

			update dm_ipListSource
				set lastSuccess = getdate(), lastCount = @nRows, lastStatus = 'OK'
				where ukey = @nUkey
		end try
		begin catch
			if @@trancount > 0
				rollback transaction
			update dm_ipListSource set lastStatus = left('ERROR loading: ' + error_message(), 1000) where ukey = @nUkey
		end catch
	end

	-- lists that have stopped refreshing
	if @cListName is null and exists (
		select 1 from dm_ipListSource (nolock)
			where isEnabled = 1 and format <> 'manual' and isnull(url, '') <> ''
				and isnull(lastSuccess, dateAdded) < dateadd(day, -7, getdate()))
	begin
		set @cSubject = 'Bot detection IP lists not refreshing @ ' + convert(varchar(20), getdate(), 120)
		set @cBody = 'These IP lists have not refreshed for over 7 days, so bot detection is working from old data:<br>'
		select @cBody = left(@cBody + listName + ': ' + isnull(lastStatus, 'never loaded') + '<br>', 8000)
			from dm_ipListSource (nolock)
			where isEnabled = 1 and format <> 'manual' and isnull(url, '') <> ''
				and isnull(lastSuccess, dateAdded) < dateadd(day, -7, getdate())
			order by listName
		insert into notification.dbo.notificationLog_stage (servername, severity, subject, message)
		values (@@servername, 3, @cSubject, @cBody)
	end

	return 0
end
GO
