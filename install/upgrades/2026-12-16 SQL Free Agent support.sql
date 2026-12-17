-- ================================================================================================
-- SQLBeat upgrade, December 2026: SQL Server Express with SQL Free Agent
--
-- For an existing SQLBeat installation. (New installations get all of this from
-- Install-SQLBeat.ps1.) Safe to run more than once. Run it in SSMS or with sqlcmd, as a sysadmin.
--
-- SQL Server Express has no SQL Server Agent; SQLBeat's jobs run there on SQL Free Agent
-- (https://www.sqlfreeagent.com), which keeps jobs in msdb like SQL Server Agent. Replaces:
--   pr_examineServer       reads running jobs on monitored Express servers from SQL Free Agent's
--                          Scheduler.dbo.pr_enumJobs instead of xp_sqlagent_enum_jobs
--   pr_monitorBigBrother   the same for SQLBeat's own server, and stops stuck jobs with
--                          Scheduler.dbo.sp_stop_job on Express
--   pr_monitorJobIntervals \  use their 2010 Scheduler branches only when that database's own
--   trg_serverGroups       /  job tables exist; with SQL Free Agent they use msdb as usual
--
-- Nothing changes on a server with SQL Server Agent.
--
-- Generated from the object scripts in databases\ (edit those, not this file).
-- ================================================================================================
SET NOCOUNT ON
GO
USE [Notification]
GO
IF OBJECT_ID(N'dbo.pr_examineServer') IS NOT NULL DROP PROCEDURE [dbo].[pr_examineServer]
GO
-- ================================================================================================
-- Notification.dbo.pr_examineServer
--
-- Main SQL Server check, run per server group by the job "SQL Detailed Check - [GROUP]". For each
-- server in dm_servers it: lists databases from master.dbo.sysdatabases and alerts on any SUSPECT
-- database; logs data and log file sizes to databaseFileSizeLog and alerts on oversized tempdb,
-- runaway log growth and sizes nearing edition limits (pr_monitorDatabaseSizes adds predictive
-- alerts); logs file I/O from dm_io_virtual_file_stats to filePerformance (reads, writes and
-- bytes); and records @@VERSION to dm_servers.
-- ================================================================================================
/****** Object:  StoredProcedure [dbo].[pr_examineServer]    Script Date: 11/6/2026 9:52:52 AM ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
--select top 100 * from notificationLog_history order by ymd desc
-- exec pr_examineServer 'sqlcluster01', 600
-- select architecture, * from dm_servers
-- update dm_servers set password = 'REDACTED', wmiPassword = 'REDACTED'
-- exec pr_examineServer 'web02', 180
CREATE procedure [dbo].[pr_examineServer] (@cServerName varchar(100), @nMinutesBackToLook int)
as
begin
-- 	declare @cServerName varchar(100)
-- 	set @cServerName = 'sqlserver\instance1'
--if @nMinutesBackToLook <> 999
--return

	set nocount on
	--set ansi_warnings off

	--***************************************
	-- I'm important!
	--***************************************
	declare @bTesting bit
	set @bTesting = 0
	--***************************************

	declare @cRunGUID uniqueIdentifier
	set @cRunGUID = NEWID()

	declare @cFriendlyName varchar(200)
	declare @cUserName varchar(100)
	declare @cPassword varchar(100)
	declare @cBuffer varchar(8000)
	declare @cMACAddress varchar(100)
	declare @cThisServerName varchar(100)
	declare @cThisMessage varchar(8000)
	declare @cThisSubject varchar(2000)
	declare @cStringToAdd varchar(2000)
	declare @cThisDatabase varchar(100)
	declare @cJobName varchar(500)

	declare @cSQLString nvarchar(4000)
	declare @cProcedureName varchar(100)
	declare @cServerNamePart varchar(200)

	declare @nArchitecture int
	declare @nSPID int
	declare @nOffHoursPriority int
	declare @nReturnStatus int
	declare @nUkeyGroup int
	declare @nMultipleBlockAlert int
	declare @nThisUkey int
	declare @nUkeyServer int
	declare @nNumSuccess int
	declare @nNumFailure int
	declare @nNumAlerts int
	declare @nNumOldAlerts int
	declare @nRowCount int

	declare @nRunStamp bigint
	declare @nLowSpaceThreshold bigint
	declare @nDiskThreshold bigint
	declare @nCPUThreshold bigint
	declare @nRunningMinutesThreshold bigint
	declare @nBlockingSecondsThreshold bigint

	declare @bIsOffHours bit
	declare @bCheckOrphanedUsers bit
	declare @bIsMaintenancePeriod bit
	declare @bIsProduction bit

	declare @dLastCheck dateTime
	declare @dLastSuccess dateTime
	declare @dLastFailure dateTime

	insert into notificationLog_history (runGUID, serverName, stepName, ukey_group) values (@cRunGUID, @cServerName, 'START', @nUkeyGroup)

--	print 'Current GUID: ' + convert(varchar(100), @cRunGUID)

	set @cThisServerName = (select settingValue from dm_settings where settingName = 'Current machine name')

	set @nRunStamp = (select dbo.fn_returnRunStamp(getDate()))

	-- We need to know if it's business hours so we can queue the low priority alerts

	if dbo.fn_isBusinessHours() = 1
		set @bIsOffHours = 0
	else
		set @bIsOffHours = 1

	select top 1
		@cFriendlyName = isnull(a.friendlyName, @cServerName),
		@cUserName = a.username,
		@cPassword = a.[password],
		@nOffHoursPriority = isnull(a.offHoursPriority, 1),
		@nUkeyGroup = a.ukey_group,
		@nLowSpaceThreshold = a.lowSpaceThreshold,
		@nDiskThreshold = a.diskUtilizationThreshold,
		@nCPUThreshold = a.cpuUtilizationThreshold,
		@nRunningMinutesThreshold = a.runningMinutesThreshold,
		@nMultipleBlockAlert = a.multipleBlocksThreshold,
		@nBlockingSecondsThreshold = a.blockingSecondsThreshold,
		@nUkeyServer = a.ukey,
		@bCheckOrphanedUsers = a.checkOrphanedUsers,
		@nArchitecture = a.architecture,
		@bIsMaintenancePeriod = case
			when a.maintenanceWindowStart is null or a.maintenanceWindowStop is null
				then 0
			when right(convert(varchar(20), getDate(), 120), 8) >= right(convert(varchar(20), a.maintenanceWindowStart, 120), 8)
				and right(convert(varchar(20), getDate(), 120), 8) <= right(convert(varchar(20), a.maintenanceWindowStop, 120), 8)
				then 1
			else 0
			end,
		@bIsProduction = isnull(b.isProduction, 0)
		from dm_servers a (nolock)
		join dm_serverGroups b (nolock) on a.ukey_group = b.ukey
		where a.serverName = @cServerName

	update dm_servers with (rowlock) set skipNextRun = 0 where serverName = @cServerName

	declare @cSharedFolder varchar(500)
	set @cSharedFolder = (select top 1 settingValue from notification.dbo.dm_settings where settingName = 'Shared Folder')

	set @cServerNamePart = @cFriendlyName

	if charindex('\', @cFriendlyName) > 0
		set @cServerNamePart = left(@cFriendlyName, charindex('\', @cFriendlyName) - 1)

	set @cProcedureName = 'pr_notificationTemp_' + replace(replace(replace(@cFriendlyName, '\', ''), '.', ''), '-', '') + '_' +
		convert(varchar(4), datepart(year, getDate())) +
		right('00' + convert(varchar(2), datepart(month, getDate())), 2) +
		right('00' + convert(varchar(2), datepart(day, getDate())), 2) +
		right('00' + convert(varchar(2), datepart(hour, getDate())), 2) +
		right('00' + convert(varchar(2), datepart(minute, getDate())), 2) +
		right('00' + convert(varchar(2), datepart(second, getDate())), 2)

	--*******************************************************************************************************************
	--*******************************************************************************************************************
	-- Clean up any orphaned temp sprocs

	create table #commands (commandString nvarchar(4000))

	insert into #commands (commandString)
	select 'drop procedure [' + name + ']' from sysobjects where name like 'pr_notificationTemp%' and crdate < dateadd(hour, -12, getDate()) and xtype = 'p'

	delete from #commands where isnull(commandString, '') = ''

	while exists (select top 1 commandString from #commands)
	begin
		set @cSQLString = (select top 1 commandString from #commands)

		begin try
			exec sp_executeSQL @cSQLString
		end try
		begin catch
			insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'Failed to clear orphaned temp sproc', @cSQLString, @nUkeyGroup)
		end catch

		delete from #commands where commandString = @cSQLString
	end

	--*******************************************************************************************************************
	-- Decide if the server is online.
	-- This fails for TestChronicle for some reason, so just skip it and hope for the best
	--*******************************************************************************************************************

	exec @nReturnStatus = pr_pingServer @cServerName

	if isnull(@nReturnStatus, 0) = 0
	begin
		insert into notificationLog_history (runGUID, serverName, stepName, ukey_group) values (@cRunGUID, @cServerName, 'FAIL: Server not pingable', @nUkeyGroup)

		return
	end

	--*******************************************************************************************************************
	-- END: Decide if the server is online
	--*******************************************************************************************************************

	create table #linkedServers (srv_name varchar(50), srv_providerName varchar(100), srv_product varchar(100),
		srv_dataSource varchar(200), srv_providerString varchar(100), srv_location varchar(100), srv_cat varchar(100))

	insert into #linkedServers
	exec sp_linkedServers

	if (select count(*) from #linkedServers where srv_dataSource = @cServerName) = 0
	begin
		insert into notificationLog_history (runGUID, serverName, stepName, ukey_group) values (@cRunGUID, @cServerName, 'Creating linked server', @nUkeyGroup)

		exec sp_addlinkedserver @server=@cServerName, @srvproduct='', @provider='SQLOLEDB', @datasrc=@cServerName
		exec sp_serveroption @cServerName, 'rpc', TRUE
		exec sp_serveroption @cServerName, 'rpc out', TRUE
		exec sp_serveroption @cServerName, 'use remote collation', FALSE

		-- if there's a local password we're to use, map all users to it
		if isnull(@cUserName, '') <> ''
			exec sp_addlinkedsrvlogin @rmtsrvname = @cServerName, @useself = 'false', @locallogin = null,
				@rmtuser = @cUserName, @rmtpassword = @cPassword
		else
			exec sp_addlinkedsrvlogin @rmtsrvname = @cServerName, @useself = 'true', @locallogin = null

	end

	--*********************************************************************************************************************
	-- Temporary Tables
	--*********************************************************************************************************************

	create table #jobHistory (ukey int identity, job_id uniqueIdentifier, jobName varchar(800), jobOutcome varchar(8000), runningSeconds int, ymd dateTime, isSuccess bit, isEnabled bit)
	create table #jobStepHistory (ukey int identity, job_id uniqueIdentifier, jobName varchar(800), stepName varchar(1000), stepOutcome varchar(8000), runningSeconds int, ymd dateTime, isSuccess bit, ymd_jobRun dateTime, stepCommand varchar(8000), stepNumber int)

	create table #orphanedUsers (dbName varchar(200), userName varchar(200))

	create table #results (ymd dateTime, ukey int identity, subject varchar(300), message varchar(8000), severity int default 1,
			isJobFailure bit default 0, isLogShippingJobFailure bit default 0, isLongRunningJob bit default 0,
			isBlocking bit default 0, isLongRunningProcess bit default 0, isDriveSpace bit default 0,
			isLogSize bit default 0, isEventLog bit default 0)

	create table #runningJobs (Job_ID uniqueidentifier, Last_Run_Date int, Last_Run_Time varchar(6), Next_Run_Date int, Next_Run_Time varchar(6),
		Next_Run_Schedule_ID int, Requested_To_Run int, Request_Source int, Request_Source_ID varchar(100), Running int,
		Current_Step int, Current_Retry_Attempt int, State int, ymd dateTime, last_run_outcome int, job_id_char varchar(100),
		nextRun dateTime, minutesRunning decimal(10,2), secondsRunning int, startTime dateTime, jobName varchar(200), spidStartTime dateTime,
		currentStepName varchar(200), currentStepText varchar(1000),
		expectedRunningSeconds int default 0, maxRunningSeconds int default 0, runStatus varchar(8000))

	create table #buffer (eventType varchar(30), parameters int, eventInfo varchar(255))

	-- Change diskio from int to bigint as we were having data coming in from WEB04 that was a bigint
	-- JReed - 04.14.16
	create table #processes (spid int, status varchar(100), login varchar(100), hostname varchar(128),
		blockedBy varchar(20), dbName varchar(128), command varchar(100), cputime bigint, diskio bigint,
		lastBatch varchar(100), programName varchar(100), buffercontents varchar(3000),
		lastBatchTime dateTime, locks varchar(4000),
		isBlocked bit default 0, isBlocker bit default 0, isWild bit default 0,
		sql_handle binary(20), ignoreSPID bit default 0,
		lastWaitType varchar(32), login_time dateTime, net_address varchar(12),
		waitType binary(2), waitTime bigint, waitResource varchar(256), ymd dateTime default getDate(),
		lastCPU bigint default 0, lastDisk bigint default 0, lastData dateTime,
		pagesInMemory bigint, diskReads bigint, diskWrites bigint, logicalReads bigint,
		numLocks bigint)

	create table #locks (spid int, dbid int, objid int, indid int, type varchar(100), resource varchar(100), mode varchar(100), status varchar(100))

	create table #lockSummary (spid int, dbid int, objid int, type varchar(100), mode varchar(100), locks int)

	create table #lockresults (tablename varchar(200))

	create table #junkString (results varchar(500))

	CREATE TABLE #drives (ukey int identity, driveLetter varchar(1), freeSpace int NULL)

	create table #databaseNames (dbname varchar(100), dbID int, isSuspect bit, isAvailable bit)

	create table #fileSizes (dbname varchar(100), objectname varchar(100), fileName varchar(100), size bigint, isLog bit default 0, fileID int)

	create table #userActivity (spid int, macAddress varchar(50), bufferContents varchar(3000), nastyLine varchar(3000), ukey int identity)

	create table #maintenancePlanFailures (job_id uniqueIdentifier, activity varchar(150), message varchar(512),
		start_time dateTime, end_time dateTime, succeeded bit)

	create table #lockedObjects (dbID bigint, objID bigint, [name] varchar(200))

	--*********************************************************************************************************************
	-- Trap the SQLServer version
	--*********************************************************************************************************************
 	set @cSQLString = '
		create procedure ' + @cProcedureName + '
		as
		begin
			insert into #junkString (results)
			select * from openquery([' + @cServerName + '], ''select @@version'')
		end'

	if exists (select * from dbo.sysobjects where [name] = @cProcedurename)
		execute('drop procedure ' + @cProcedureName)

	insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'SQL Version', @cSQLString, @nUkeyGroup)

	begin try

		exec sp_executeSQL @cSQLString

		if @bTesting = 1
			print @cSQLString
		EXECUTE(@cProcedureName)

	end try
	begin catch
		set @cSQLString = error_message()

		-- if we've already had an alert of this type in the last 15 minutes, then log an error.
		if exists (select top 1 ukey from notificationLog_history (nolock) where servername = @cServerName and stepName = 'Failed to determine SQL Version' and ymd >= dateadd(minute, -15, getDate()))
		begin
			set @cThisSubject = 'Server not responding at ' + convert(varchar(20), getDate(), 120)
			set @cThisMessage = 'Server not responding at ' + convert(varchar(20), getDate(), 120) + '. <br>' + @cSQLString

			insert into notificationLog_stage (ymd, severity, subject, message, isJobFailure, isLogShippingJobFailure, isLongRunningJob, isBlocking, isLongRunningProcess, isDriveSpace, isLogSize, isEventLog, serverName) values
				(getDate(), 1, @cThisSubject, @cThisMessage, 0, 0, 0, 0, 0, 0, 0, 0, @cServerName)
		end

		insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'Failed to determine SQL Version', @cSQLString, @nUkeyGroup)

		return

	end catch

	declare @cVersion varchar(500)
	set @cVersion = (select top 1 results from #junkString)

	update dm_servers with (rowlock)
		set serverVersion = @cVersion
		where ukey = @nUkeyServer
			and isnull(serverVersion, '') <> @cVersion

	if @@ROWCOUNT > 0
	begin
		-- here, the SQL version changed
		insert into #results (message, severity, subject) values ('SQL version changed to ' + @cVersion, 1, 'SQL version changed to ' + @cVersion)
	end

	--print 'Found version: ' + @cVersion
	--print 'Existing architecture: ' + convert(varchar(20), @nArchitecture)

	if isnull(@nArchitecture, 0) <> case when @cVersion like '%x64%' then 64 else 32 end
	begin
		update dm_servers with (rowlock)
			set architecture = case when @cVersion like '%x64%' then 64 else 32 end
			where ukey = @nUkeyServer
	end

	truncate table #junkString

	--*********************************************************************************************************************
	-- Create a list of all remote databases
	--*********************************************************************************************************************
	set @cSQLString = '
		create procedure ' + @cProcedureName + '
		as
		begin
			insert into #databaseNames (dbName, dbID, isAvailable, isSuspect)
			select [name], [dbID], isAvailable, isSuspect
				from openquery([' + @cServerName + '], ''
					select [name], [dbid],
						case
							when
								(status & 32) <> 32 -- loading
								and (status & 64) <> 64 -- prerecovery
								and (status & 128) <> 128 -- recovery
								and (status & 512) <> 512 -- offline
								and (status & 4096) <> 4096 -- single user
								and databasepropertyex([name], ''''IsInStandby'''') = 0
								then 1
								else 0
								end as isAvailable,
						case
							when
								databaseproperty([name], ''''IsSuspect'''') = 0
								and databasepropertyex([name], ''''Status'''') <> ''''SUSPECT''''
								then 0
								else 1
								end as isSuspect
						from master.dbo.sysdatabases (nolock)
					'')
		end'

	if exists (select * from dbo.sysobjects where [name] = @cProcedurename)
		execute('drop procedure ' + @cProcedureName)

	insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'Determine Database names', @cSQLString, @nUkeyGroup)
	exec sp_executeSQL @cSQLString

	if @bTesting = 1
		print @cSQLString
	EXECUTE(@cProcedureName)

	--*********************************************************************************************************************
	-- Identify any suspect remote databases
	--*********************************************************************************************************************
	if (select count(*) from #databaseNames where isSuspect = 1) > 0
	begin
		-- pause for 5 seconds to allow any database state change in progress to complete, just in case
		waitfor delay '00:00:10'

		create table #suspectDatabases (dbName varchar(500))

		-- let's do some validating here; we seem to be catching LS databases as they transition into a RESTORE state

		set @cSQLString = '
			create procedure ' + @cProcedureName + '
			as
			begin
				insert into #suspectDatabases (dbName)
				select [name]
					from openquery([' + @cServerName + '], ''
						select [name],
							case
								when
									databaseproperty([name], ''''IsSuspect'''') = 0
									and databasepropertyex([name], ''''Status'''') <> ''''SUSPECT''''
									then 0
									else 1
									end as isSuspect
							from master.dbo.sysdatabases (nolock)
						'')
					where isSuspect = 1
			end'

		if exists (select * from dbo.sysobjects where [name] = @cProcedurename)
			execute('drop procedure ' + @cProcedureName)

		insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'Validating SUSPECT databases', @cSQLString, @nUkeyGroup)
		exec sp_executeSQL @cSQLString

		if @bTesting = 1
			print @cSQLString
		EXECUTE(@cProcedureName)

		insert into #results (message, severity, subject)
		select 'Database ' + dbName + ' is SUSPECT', 1, 'Database ' + dbName + ' is SUSPECT'
			from #suspectDatabases


		drop table #suspectDatabases
	end

	delete from #databaseNames where isSuspect = 1 or isAvailable = 0

	--*********************************************************************************************************************
	-- Orphaned Users
	--*********************************************************************************************************************
	if @bCheckOrphanedUsers = 1
	begin

		set @cSQLString = '
			create procedure ' + @cProcedureName + '
			as
			begin
				declare @cDatabaseName varchar(200)
				declare @cSQLString nvarchar(4000)

				SET @cSQLString = ''''
				SET @cDatabaseName = ''''

				WHILE @cDatabaseName IS NOT NULL
				BEGIN
					select @cDatabaseName = MIN(name)
						FROM [' + @cServerName + '].master.dbo.sysdatabases
						WHERE name NOT IN (''master'', ''model'', ''tempdb'', ''msdb'', ''distribution'', ''pubs'', ''northwind'')
							and (
								(status & 32) <> 32 -- loading
								and (status & 64) <> 64 -- prerecovery
								and (status & 128) <> 128 -- recovery
								and (status & 512) <> 512 -- offline
								and (status & 4096) <> 4096 -- single user
								)
							and databasepropertyex([name], ''IsInStandby'') = 0
							and databaseproperty([name], ''IsSuspect'') = 0
							and databasepropertyex([name], ''Status'') <> ''SUSPECT''
							AND name > @cDatabaseName

					IF @cDatabaseName IS NULL BREAK

					SET @cSQLString = ''
				SELECT '''''' + @cDatabaseName + '''''' AS dbName,
					a.[name] AS userName

					FROM [' + @cServerName + '].['' + @cDatabaseName + ''].dbo.sysusers a
					left outer join [' + @cServerName + '].master.dbo.syslogins b on a.sid = b.sid

					WHERE a.islogin = 1
						AND a.name not in (''''guest'''', ''''sys'''', ''''information_schema'''')
						AND b.sid is null''

					insert into #orphanedUsers (dbName, userName)
					EXEC sp_executeSQL @cSQLString
				END
			 end'

		if exists (select * from dbo.sysobjects where [name] = @cProcedurename)
			execute('drop procedure ' + @cProcedureName)

		insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'Orphaned Users', @cSQLString, @nUkeyGroup)

		exec sp_executeSQL @cSQLString

		if @bTesting = 1
			print @cSQLString
		EXECUTE(@cProcedureName)

		delete from #orphanedUsers where userName = 'dbo'

		insert into #results (message, severity, subject)
		select
			'User ' + isnull(userName, 'N/A') + ' is orphaned within [' + isnull(dbName, 'N/A') + '].' as message,
			3 as severity,
			'User ' + isnull(userName, 'N/A') + ' is orphaned within [' + isnull(dbName, 'N/A') + '].' as subject
			from #orphanedUsers
	end


	--*********************************************************************************************************************
	-- SQL Error Log
	--*********************************************************************************************************************
	if not replace(@cVersion, space(1), space(0)) like '%sqlserver2000%'
	begin
		create table #sqlErrors (ymd dateTime, processInfo varchar(100), logMessage varchar(8000), nastyLine varchar(max), ukey int identity)

		--***********************************************************
		-- current error log
		if @cUserName is not null
			set @cSQLString = 'osql -S' + @cServerName + ' -U' + @cUserName + ' -P"' + @cPassword + '" -n -h-1 -w8000 -s"|" -dmaster -Q "exec master.dbo.sp_readerrorlog"'
		else
			set @cSQLString = 'osql -S' + @cServerName + ' -E -n -h-1 -w8000 -s"|" -dmaster -Q "exec master.dbo.sp_readerrorlog"'

		insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'Reading current error log', @cSQLString, @nUkeyGroup)

		insert into #sqlErrors (nastyLine)
		exec master..xp_cmdShell @cSQLString

		delete from #sqlErrors where nastyLine = ''or nastyLine = 'null'

		update #sqlErrors
			set ymd = dbo.fn_returnListItem(nastyLine, 1, '|'),
				processInfo = dbo.fn_returnListItem(nastyLine, 2, '|'),
				logMessage = dbo.fn_returnListItem(nastyLine, 3, '|')
			where charindex('|', nastyLine) > 0

		delete from #sqlErrors where ymd is null

		--***********************************************************
		-- previous error log, if it's just cycled and if we have previous data we need to complete
		if exists (
			select top 1 ukey
				from #sqlErrors
				where ymd > (select isnull(max(ymd), dateAdd(week, -2, getDate())) from sqlErrorLog (nolock) where serverName = @cServerName)
					and processInfo like '%server%'
					and logMessage like '%microsoft sql server%'
			)
			and (select count(*) from sqlErrorLog (nolock) where serverName = @cServerName) > 0
		begin

			if @cUserName is not null
				set @cSQLString = 'osql -S' + @cServerName + ' -U' + @cUserName + ' -P"' + @cPassword + '" -n -h-1 -w8000 -s"|" -dmaster -Q "exec master.dbo.sp_readerrorlog 1"'
			else
				set @cSQLString = 'osql -S' + @cServerName + ' -E -n -h-1 -w8000 -s"|" -dmaster -Q "exec master.dbo.sp_readerrorlog 1"'

			insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'Reading previous error log', @cSQLString, @nUkeyGroup)

			insert into #sqlErrors (nastyLine)
			exec master..xp_cmdShell @cSQLString

			delete from #sqlErrors where nastyLine = ''or nastyLine = 'null'

			update #sqlErrors
				set ymd = dbo.fn_returnListItem(nastyLine, 1, '|'),
					processInfo = dbo.fn_returnListItem(nastyLine, 2, '|'),
					logMessage = dbo.fn_returnListItem(nastyLine, 3, '|')
				where charindex('|', nastyLine) > 0
					and ymd is null

			delete from #sqlErrors where ymd is null

		end

		insert into sqlErrorLog (ymd, processInfo, logMessage, serverName)
		select ymd, processInfo, logMessage, @cServerName
			from #sqlErrors
			where ymd > (select isnull(max(ymd), dateAdd(week, -2, getDate())) from sqlErrorLog (nolock) where serverName = @cServerName)
			order by ymd

		drop table #sqlErrors
	end

--	--*********************************************************************************************************************
--	-- Blocked processes
--	--*********************************************************************************************************************
--
--	if @cServername not like '%newsql%'
--		and @cServerName not in ('rt-pricebook2', 'chronicle2')
--		and not (@bIsOffHours = 1 and (
--			@cServerName like '%test%'
--			or @cServerName like '%stby%'
--			or @cServerName like '%dev%'
--			or @cServerName like '%deploy%'
--			))
--	begin

		set @cSQLString = 'select * from openQuery([' + @cServerName + '], ''
			SELECT a.spid, a.status, convert(sysname, rtrim(a.loginame)) as login, a.hostname,
					case when a.blocked = 0 Then space(0) else convert(varchar(5), a.blocked) end as blkBy,
					b.[name] as DBName, a.cmd as command, a.cpu as cputime, a.physical_io as diskio,
					substring( convert(varchar,a.last_batch,111) ,6  ,5 ) + space(1) + substring( convert(varchar,a.last_batch,113) ,13 ,8 ) as LastBatch,
					a.program_name, a.lastWaitType, a.login_time, a.net_address, a.last_batch, a.waitType, a.waitTime, a.waitResource,
					getDate() as ymd
					from master.dbo.sysprocesses a (nolock)
					left outer join master.dbo.sysdatabases b (nolock) on a.dbid = b.dbid
					where a.spid > 50'')'

		insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'Running processes', @cSQLString, @nUkeyGroup)

		insert into #processes (spid, status, login, hostname, blockedby, dbname, command, cputime, diskio,
			lastbatch, programName, lastWaitType, login_time, net_address, lastBatchTime, waitType, waitTime,
			waitResource, ymd)
		exec sp_executeSQL @cSQLString

		create clustered index ix_tmp_processes on #processes (spid) with fillfactor = 80

		if replace(@cVersion, space(1), space(0)) like '%sqlserver2005%' or replace(@cVersion, space(1), space(0)) like '%sqlserver2008%' or replace(@cVersion, space(1), space(0)) like '%sqlserver2012%' or replace(@cVersion, space(1), space(0)) like '%sqlserver2014%'
		begin
			create table #processActivity (spid int, cpuTime bigint, pagesInMemory bigint, reads bigint, writes bigint, logicalReads bigint)
			create table #processLocks (spid int, numLocks bigint)

			-- this is sql2005 SP3 specific
			set @cSQLString = 'select * from openQuery([' + @cServerName + '], ''select session_id, cpu_time, memory_usage, reads, writes, logical_reads from SYS.DM_EXEC_SESSIONS'')'
			insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'Running processes resource utilization', @cSQLString, @nUkeyGroup)

			begin try
				insert into #processActivity
				exec sp_executeSQL @cSQLString
			end try
			begin catch
				insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'Error determining running processes resource utilization', @cSQLString, @nUkeyGroup)
			end catch

			-- this is sql2005 specific
			set @cSQLString = 'select * from openQuery([' + @cServerName + '], ''select request_session_id, count(*) as numLocks from sys.dm_tran_locks group by request_session_id'')'
			insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'Number of locks', @cSQLString, @nUkeyGroup)

			begin try
				insert into #processLocks
				exec sp_executeSQL @cSQLString
			end try
			begin catch
				insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'Error determining number of locks', @cSQLString, @nUkeyGroup)
			end catch


			update #processes
				set cpuTime = b.cpuTime,
					pagesInMemory = b.pagesInMemory,
					diskReads = b.reads,
					diskWrites = b.writes,
					logicalReads = b.logicalReads
				from #processes a
				join #processActivity b on a.spid = b.spid

			update #processes
				set numLocks = b.numLocks
				from #processes a
				join #processLocks b on a.spid = b.spid

			drop table #processActivity
			drop table #processLocks
		end

		declare @dLastProcessCheck dateTime
		set @dLastProcessCheck = (select max(ymd) from processLog where serverName = @cServerName)

		if isnull(@dLastProcessCheck, '') <> ''
			update #processes
				set lastCPU = b.cpuTime,
					lastDisk = b.diskIO,
					lastData = b.ymd
				from #processes a
				join processLog b (nolock) on a.spid = b.spid
					and b.serverName = @cServerName
					and b.ymd = @dLastProcessCheck
					and isnull(a.programName, '') = isnull(b.programName, '')
					and isnull(a.hostname, '') = isnull(b.hostname, '')
					and isnull(a.login, '') = isnull(b.login, '')

--		set @cSQLString = '
--			create procedure ' + @cProcedureName + '
--			as
--			begin
--				declare @cSQLString nvarchar(4000)
--
--				insert into #processes (spid, status, login, hostname, blockedby, dbname, command, cputime, diskio,
--					lastbatch, programName, lastWaitType, login_time, net_address, lastBatchTime, waitType, waitTime, waitResource)
--
--				set @cSQLString = ''select * from openQuery([' + @cServerName + '], ''
--				SELECT
--					a.spid,
--					a.status,
--					convert(sysname, rtrim(a.loginame)) as login,
--					a.hostname,
--					case when a.blocked = 0 Then ''  .''
--						else convert(varchar(5), a.blocked)
--						end as blkBy,
--					b.[name] as DBName,
--					a.cmd as command,
--					a.cpu as cputime,
--					a.physical_io as diskio,
--					substring( convert(varchar,a.last_batch,111) ,6  ,5 ) + '' '' + substring( convert(varchar,a.last_batch,113) ,13 ,8 ) as LastBatch,
--					a.program_name,
--					a.lastWaitType,
--					a.login_time,
--					a.net_address,
--					a.last_batch,
--					a.waitType,
--					a.waitTime,
--					a.waitResource
--
--					from [' + @cServerName + '].master.dbo.sysprocesses a
--					left outer join [' + @cServerName + '].master.dbo.sysdatabases b on a.dbid = b.dbid
--					where a.spid > 50
--			end'
--
--		if exists (select * from dbo.sysobjects where [name] = @cProcedurename)
--			execute('drop procedure ' + @cProcedureName)
--
--		insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'Running processes', @cSQLString, @nUkeyGroup)
--		exec sp_executeSQL @cSQLString

		update #processes
			set blockedBy = rtrim(ltrim(replace(blockedBy, '.', '')))

		-- get rid of any system processes that we don't so much care about
		update #processes
			set ignoreSPID = 1
			where rtrim(command) in ('LOG WRITER', 'CHECKPOINT SLEEP', 'TASK MANAGER',
					'AWAITING COMMAND', 'GHOST CLEANUP', 'DBCC', 'BACKUP', 'SIGNAL HANDLER', 'LOCK MONITOR', 'DbccFilesCompact')
				or rtrim(ltrim(hostName)) = '.'
				or rtrim(ltrim(hostname)) = @@servername
				or rtrim(ltrim(hostname)) = (select settingValue from dm_settings where settingName = 'Current machine name' and settingValue is not null)
				or (ISNULL(login, '') like '%system' and bufferContents like '%regularTrim%' and DATEDIFF(second, lastBatchTime, ymd) < 90) -- we want to filter out the regular trim job

		-- blocked
		update #processes
			set isBlocked = 1
			from #processes a
			join (
				select a.spid
					from #processes a
					left outer join #processes b on a.blockedBy = b.spid
					where a.blockedBy <> ''
						-- we don't care if both SPIDs are restoring logs because there isn't really much we can do about it
						and isnull(a.command, '') not like '%RESTORE LOG%'
						and isnull(b.command, '') not like '%RESTORE LOG%'
						and a.spid <> b.spid
						and not (isnull(a.login, '') = 'CORP\SQLADMIN' and isnull(b.login, '') = 'CORP\SQLADMIN')
						and not (isnull(b.login, '') = '' and isnull(rtrim(b.command), '') = '')
				) b on a.spid = b.spid

		update #processes
			set isBlocker = 1
			where spid in (select distinct blockedBy from #processes where blockedBy <> '')

		-- wild, because of CPU or Disk utilization
		update #processes
			set isWild = 1
			from #processes
			where (cpuTime - lastCPU > @nCPUThreshold or diskIO - lastDisk > @nDiskThreshold)

--				and command <> 'AWAITING COMMAND'
				and programName <> 'SQLAgent - Alert Engine'
				and rtrim(command) not in ('LOG WRITER', 'CHECKPOINT SLEEP', 'TASK MANAGER',
					'GHOST CLEANUP', 'DBCC', 'RESTORE LOG', 'KILLED/ROLLBACK')
				and rtrim(command) not like '%backup%'
				and rtrim(command) not like '%restore%'
				and rtrim(command) not like '%sp%ms%repl%'
				and dbName not in ('msdb', 'distribution', 'master')
				and programName not like '%repl%'

				-- this is a job, and we'll catch it elsewhere
				and programName not like '%SQLAGENT%'
				and (
					abs(dateDiff(minute, lastBatchTime, ymd)) >= 5 --between 5 and @nMinutesBackToLook*3
					or datePart(year, lastbatchTime) = 1900
					)

		-- wild, because of runtime
		update #processes
			set isWild = 1
			from #processes
			where dateDiff(minute, lastBatchTime, ymd) > @nRunningMinutesThreshold
				and (cpuTime > @nCPUThreshold or diskIO > @nDiskThreshold) -- look at total time here
				and command <> 'AWAITING COMMAND'
				and programName <> 'SQLAgent - Alert Engine'
				and rtrim(command) not in ('LOG WRITER', 'CHECKPOINT SLEEP', 'TASK MANAGER',
					'GHOST CLEANUP', 'DBCC', 'RESTORE LOG', 'KILLED/ROLLBACK')
				and rtrim(command) not like '%backup%'
				and rtrim(command) not like '%restore%'
				and rtrim(command) not like '%sp%ms%repl%'
				and dbName not in ('msdb', 'distribution', 'master')

				-- this is a job, and we'll catch it elsewhere
				and programName not like '%SQLAGENT%'
				and programName not like '%repl%'

				and (cpuTime > 1000 or diskIO > 1000)

		update #processes
			set hostname = b.hostname,
				login = b.login
			from #processes a
			join (
				select spid, max(hostname) as hostname, max(login) as login
					from #processes
					group by spid
				) b on a.spid = b.spid
			where isnull(a.hostname, '') = ''
				or isnull(a.login, '') = ''

		--*********************************************************************************************************************
		-- begin INPUTBUFFER: for each SPID, figure out what the last command they sent over is

		if @cUserName is not null
		begin
			-- with password, for stores
			set @cSQLString = 'osql -S' + @cServerName + ' -U' + @cUserName + ' -P"' + @cPassword + '" -n -h-1 -w300 -dmaster -i"' + @cSharedFolder + '\all_user_activity.SQL"'
		end
		else
		begin
			-- without password, for local boxes that'll accept sqladmin under windows authentication
			set @cSQLString = 'osql -S' + @cServerName + ' -E -n -h-1 -w300 -dmaster -i"' + @cSharedFolder + '\all_user_activity.SQL"'
		end

		insert into #userActivity (nastyLine)
		exec master..xp_cmdShell @cSQLString

		update #userActivity set nastyLine = rtrim(ltrim(replace(replace(replace(nastyLine, char(9), ''), char(13), ''), '  ', ' ')))

		delete from #userActivity where nastyLine = ''or nastyLine = 'null'

		update #userActivity
			set spid = dbo.fn_returnListItem(nastyLine, 1, '||'),
				macAddress = dbo.fn_returnListItem(nastyLine, 2, '||'),
				bufferContents = dbo.fn_returnListItem(nastyLine, 3, '||')
			where left(nastyLine, 2) = '||'

		update #userActivity
			set bufferContents = nastyLine
			where spid is null

		update #userActivity
			set nastyLine = null

		set @cBuffer = ''

		update #userActivity
			set @cBuffer = bufferContents = left(case when spid is null then @cBuffer else '' end + isnull(bufferContents, '') + char(13), 3000),
				@cMacAddress = macAddress = case when macAddress is null then @cMacAddress else macAddress end,
				@nSPID = spid = case when spid is null then @nSPID else spid end

		update #processes
			set buffercontents = left(b.bufferContents, 3000)
			from #processes a
			join (
				select a.spid, a.macAddress, a.bufferContents
					from #userActivity a
					join (
						select spid, macAddress, max(ukey) as ukey
							from #userActivity
							group by spid, macAddress
						) b on a.spid = b.spid
							and a.macAddress = b.macAddress
							and a.ukey = b.ukey
				) b on a.spid = b.spid
				and a.net_address = b.macAddress

		-- if the SPID's last command includes a single quote, incorporating it into the string causes all sorts of problems
		update #processes
			set command = replace(command, '''', '"'),
				buffercontents = replace(replace(replace(replace(buffercontents, '''', '"'), '**', '*'), '**', '*'), '**', '*'),
				hostname = rtrim(ltrim(replace(hostname, '  ', ' ')))

--		update #processes
--			set ignoreSPID = 1
--			where bufferContents like '%sp_repl%'
--				or bufferContents like '%repl%'
--				or dbName = 'distribution'

		insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'Input buffer for running SPIDs', @cSQLString, @nUkeyGroup)

		-- end INPUTBUFFER
		--*********************************************************************************************************************


		--*********************************************************************************************************************
		-- BEGIN locks held by SPIDs which are blocked or are blocking
		set @nSPID = 0

		declare @nDBID int
		declare @nObjID int
		declare @nLocks int
		declare @cMode varchar(10)
		declare @cLockType varchar(20)
		declare @cDatabaseName varchar(100)
		declare @cLocks varchar(4000)
		declare @cTableName varchar(200)

		-- identify all locks held
		if exists (select top 1 * from #processes where command <> 'awaiting command')
		begin
			set @cSQLString = '
				create procedure ' + @cProcedureName + '
				as
				begin
					insert into #locks
					select *
						from openquery([' + @cServerName + '],''set fmtonly off; exec master.dbo.sp_lock'')

					insert into #lockSummary
					select
						isnull(spid, 0),
						isnull(dbid, 0) as dbid,
						isnull(objid, 0) as objid,
						isnull(type, '''') as type,
						isnull(mode, '''') as mode,
						count(*) as locks
						from #locks
						where objid <> 0
						group by spid, dbid, objid, type, mode

					insert into #lockSummary
					select *
						from openquery([' + @cServerName + '],''
							select
								isnull(req_spid, 0) as spid,
								isnull(rsc_dbid, 0) as rsc_dbid,
								isnull(rsc_objid, 0) as rsc_objid,
								case when isnull(req_status, 0) = 1 then ''''Granted''''
									when isnull(req_status, 0) = 2 then ''''Converting''''
									when isnull(req_status, 0) = 3 then ''''Waiting''''
									else ''''Unknown''''
									end as type,
								'''''''' as mode,
								count(*)
								from master.dbo.syslockinfo (nolock)
								where rsc_objid <> 0
								group by req_spid, rsc_dbid, rsc_objid,
									case when isnull(req_status, 0) = 1 then ''''Granted''''
										when isnull(req_status, 0) = 2 then ''''Converting''''
										when isnull(req_status, 0) = 3 then ''''Waiting''''
										else ''''Unknown''''
										end'')
				end'

			if exists (select * from dbo.sysobjects where [name] = @cProcedurename)
				execute('drop procedure ' + @cProcedureName)

			insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'Identify all locks held', @cSQLString, @nUkeyGroup)


			begin try
				exec sp_executeSQL @cSQLString
			end try
			begin catch
				insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'Error creating SP to determine locks', @cSQLString, @nUkeyGroup)
			end catch

			if @bTesting = 1
				print @cSQLString

			if exists (select top 1 name from sysobjects where name = @cProcedureName)
			begin
				begin try
					EXECUTE(@cProcedureName)
				end try
				begin catch
					insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'Error determining locks', @cSQLString, @nUkeyGroup)
				end catch
			end

			-- now, scan through each database and get a list of locked objects

			truncate table #lockedObjects
			set @nDBID = 0
			while exists (select top 1 [dbID] from #locks where [dbID] > @nDBID)
			begin
				select top 1
					@nDBID = [dbID]
					from #locks
					where [dbID] > @nDBID
					order by [dbID]

				set @cDatabaseName = (select top 1 [dbname] from #databaseNames where [dbID] = @nDBID)
				if isnull(@cDatabaseName, '') = '' or @cDatabaseName in ('tempdb', 'master', 'model', 'msdb', 'reportserver')
					continue

				set @cSQLString = '
					create procedure ' + @cProcedureName + '
					as
					begin
						insert into #lockedObjects ([dbID], [name], [objid])
						select distinct ' + convert(varchar(20), @nDBID) + ' as dbID, [name], id from [' + @cServerName + '].[' + @cDatabaseName + '].dbo.sysobjects where id in ('

				select @cSQLString = @cSQLString + convert(varchar(20), [objid]) + ', '
					from (
						select distinct [objid] from #locks	where [dbID] = @nDBID
						) a

				if right(@cSQLString, 2) = ', '
					set @cSQLString = left(@cSQLString, len(@cSQLString) - 1)

				set @cSQLString = @cSQLString + ')
					end'

				if exists (select * from dbo.sysobjects where [name] = @cProcedurename)
					execute('drop procedure ' + @cProcedureName)

				begin try
					insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'Creating ' + @cProcedureName + ' to get lock info', @cSQLString, @nUkeyGroup)
					exec sp_executeSQL @cSQLString
				end try
				begin catch

					set @cThisMessage = left('ERROR: ' + error_message(), 500)
					insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, @cThisMessage, @cSQLString, @nUkeyGroup)

				end catch

				if @bTesting = 1
					print @cSQLString

				if exists (select top 1 name from sysobjects where name = @cProcedureName)
				begin
					begin try
						insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'Executing sproc to get locked object info', @cProcedureName, @nUkeyGroup)

						EXECUTE(@cProcedureName)

						insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'Success!', @cProcedureName, @nUkeyGroup)
					end try
					begin catch
						set @cThisMessage = 'ERROR: ' + error_message()
						insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, @cThisMessage, @cSQLString, @nUkeyGroup)
					end catch
				end
			end

			set @nRowCount = (select count(*) from #processes where command <> 'awaiting command')

			insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, convert(varchar(20), @nRowCount) + ' active SPIDs', null, @nUkeyGroup)

			-- now, identify the resources being locked for each running SPID
			while exists (
				select top 1 spid
					from #processes
					where command <> 'awaiting command'
						and spid > @nSPID
					order by spid
				)
			begin

				select top 1 @nSPID = spid
					from #processes
					where command <> 'awaiting command'
						and spid > @nSPID
					order by spid


				set @cLocks = ''

				select @cLocks = left(@cLocks +
						isnull(rtrim(ltrim(c.dbname)), '') + '.' +
						isnull(rtrim(ltrim(b.[name])), '') + ': ' +
						isnull(a.type, '') + ', ' +
						isnull(a.mode, '') +
						isnull('(' + convert(varchar(20), a.locks) + ')', '') +
						char(13)
					, 4000)
					from #lockSummary a
					left outer join #lockedObjects b on a.dbID = b.dbID
						and a.objID = b.objID
					left outer join #databaseNames c on a.dbID = c.dbID
					where a.spid = @nSPID

				while charindex('__', @cLocks) > 0
					set @cLocks = replace(@cLocks, '__', '_')

				update #processes
					set locks = @cLocks
					where spid = @nSPID

			end

		end

		insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'Locks updated in #processes', null, @nUkeyGroup)


		-- END locks held by running processes
		--*********************************************************************************************************************

		begin try
			insert into processLog(serverName, spid, status, login, hostname, blockedBy, dbName, command, cputime, diskio,
				lastbatch, programName,	buffercontents, lastBatchTime, locks, isBlocked, isBlocker, isWild, sql_handle,
				lastWaitType, login_time, net_address, waitType, waitTime, waitResource, ymd,
				pagesInMemory, diskReads, diskWrites, logicalReads, numLocks)
			select @cServerName, spid, status, login, hostname, blockedBy, dbName, command, cputime, diskio,
				lastbatch, programName,	buffercontents, lastBatchTime, locks, isBlocked, isBlocker, isWild, sql_handle,
				lastWaitType, login_time, net_address, waitType, waitTime, waitResource, ymd,
				pagesInMemory, diskReads, diskWrites, logicalReads, numLocks

				from #processes
		end try
		begin catch
			set @cThisMessage = left('ERROR inserting into PROCESSLOG: ' + error_message(), 500)
			insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, @cThisMessage, @cSQLString, @nUkeyGroup)
		end catch

		-- lots of blocking in Replication
		insert into #results (message, severity, subject, isBlocking)
		select
			convert(varchar(20), count(distinct spid)) + ' Replication SPIDs ' +
				'and ' + convert(varchar(20), count(*)) + ' threads ' +
				'blocked ' +
				'at ' + convert(varchar(20), getDate(), 120) + '.' as message,
			3 as severity,
			convert(varchar(20), count(distinct spid)) + ' Replication SPIDs ' +
				'blocked.' as subject,
			1 as isBlocking
			from #processes
			where (isBlocked = 1 or isBlocker = 1)
				and (
					bufferContents like '%sp_repl%'
					or bufferContents like '%repl%'
					or dbName = 'distribution'
					)
				-- and it's been hosed up for more than 20 minutes
				and waitTime > 60000 * 20
			having count(*) >= 4

--		-- if there's just a little bit of blocking, go easy
--		if (
--			select count(*)
--				from #processes a
--				left outer join #processes b on a.blockedBy = b.spid
--				where a.isBlocked = 1
--					and a.ignoreSpid = 0
--					and abs(dateDiff(second, b.lastBatchTime, a.lastBatchTime)) >= @nBlockingSecondsThreshold
--			) <= 2
--		begin
--			-- here we have blocking, but it's no more than two SPIDs so we consider how long blocking has been running
--			insert into #results (message, severity, subject, isBlocking)
--			select distinct left('A process which belongs to SPID ' + isnull(convert(varchar(20), a.spid), 'A') + '(' + isnull(a.hostname, '') + ':' + isnull(a.login, '') + ') ' +
--				'is being blocked in the ' + isnull(a.dbName, '') + ' database ' +
--				'by SPID ' + isnull(convert(varchar(20), b.spid), 'B') + '(' + isnull(b.hostname, '') + ':' + isnull(b.login, '') + '). ' + char(13) + char(13) +
--				'********************************************' + char(13) +
--				'Blockee Code (' + isnull(rtrim(a.command), '') + '): ' + char(13) +
--				'Batch Start: ' + convert(varchar(20), a.lastBatchTime, 120) + char(13) +
--				'********************************************' + char(13) +
--					left(isnull(a.buffercontents, ''), 500) + char(13) + char(13) +
--				'********************************************' + char(13) +
--				'Blocker Code (' + isnull(rtrim(b.command), '') + '): ' + char(13) +
--				'Batch Start: ' + convert(varchar(20), b.lastBatchTime, 120) + char(13) +
--				'********************************************' + char(13) +
--					left(isnull(b.bufferContents, ''), 500) + char(13) + char(13) +
--				'********************************************' + char(13) +
--				'Blockee locks: ' + char(13) +
--				'********************************************' + char(13) +
--					isnull(a.locks, '') + char(13) +
--				'********************************************' + char(13) +
--				'Blocker locks: ' + char(13) +
--				'********************************************' + char(13) +
--					isnull(b.locks, '')
--				, 8000),
--				2 as severity,
--				'User ' + isnull(b.login, '') + ' (' + isnull(convert(varchar(20), b.spid), 'B') + ') ' +
--					'began blocking in ' + isnull(a.dbName, '') + ' ' +
--					'at ' + right(convert(varchar(20), isnull(b.lastBatchTime, ''), 120), 8) + '. ' as subject,
--				1 as isBlocking
--				from #processes a
--				left outer join #processes b on a.blockedBy = b.spid
--				where a.isBlocked = 1
--	--				and not (isnull(a.locks, '') = '' and isnull(b.locks, '') = '')
--	--				and not (isnull(a.locks, '') not like '%waiting%' and isnull(b.locks, '') not like '%waiting%')
--					and a.blockedBy <> ''
--					and a.ignoreSPID = 0
--					and abs(dateDiff(second, b.lastBatchTime, a.lastBatchTime)) >= @nBlockingSecondsThreshold
--		end
--		else
--		begin

-- print 'lots of blocking'

			declare @nNumRecentAlerts int

			set @nNumRecentAlerts = (select count(*) from notificationLog (nolock) where isBlocking = 1 and ymd >= dateAdd(minute, -15, getDate()) and servername = @cServerName)

			-- here, we have many SPIDs being blocked
			insert into #results (message, severity, subject, isBlocking)
			select
				convert(varchar(20), count(distinct spid)) + ' SPIDs involved in blocking. Max blocking/running time ' + convert(varchar(20), max(waitTime)) + 'ms. '+ char(13) +
					'Snapshot time: ' + convert(varchar(20), ymd, 120) + char(13) +
					'In the last 15 minutes, ' + convert(varchar(20), @nNumRecentAlerts) + ' other instances of extreme blocking observed.',
				case when @nNumRecentAlerts >= 3 then 1 else 2 end as severity,
				convert(varchar(20), count(distinct spid)) + ' SPIDs involved in blocking at ' + right(convert(varchar(20), max(ymd), 120), 8) + '. ' as subject,
				1 as isBlocking
				from #processes a
				where (a.isBlocked = 1 or isBlocker = 1)
					and a.blockedBy <> ''
					and a.ignoreSPID = 0
					and not (a.isBlocked = 1 and a.command = 'DbccFilesCompact') -- we don't care if DB maintenance tasks are being blocked by user tasks
				group by ymd
				having count(distinct spid) >= 10
					and max(waitTime) > 15000

			-- if there's a lot of blocking being reported above already, don't bother with the detail
			if @@rowcount = 0
			begin
				-- here, we have a lot of long blocking and we're very concerned
				insert into #results (message, severity, subject, isBlocking)
				select distinct left('A process which belongs to SPID ' + isnull(convert(varchar(20), a.spid), 'A') + '(' + isnull(a.hostname, '') + ':' + isnull(a.login, '') + ') ' +
					'is being blocked in the ' + isnull(a.dbName, '') + ' database ' +
					'by SPID ' + isnull(convert(varchar(20), b.spid), 'B') + '(' + isnull(b.hostname, '') + ':' + isnull(b.login, '') + '). ' + char(13) +
					'Waiting time: ' + convert(varchar(20), a.waitTime) + 'ms' + char(13) +  char(13) +
					'********************************************' + char(13) +
					'Blockee Code (' + isnull(rtrim(a.command), '') + '): ' + char(13) +
					'Batch Start: ' + convert(varchar(20), a.lastBatchTime, 120) + char(13) +
					'********************************************' + char(13) +
						left(isnull(a.buffercontents, ''), 500) + char(13) + char(13) +
					'********************************************' + char(13) +
					'Blocker Code (' + isnull(rtrim(b.command), '') + '): ' + char(13) +
					'Batch Start: ' + convert(varchar(20), b.lastBatchTime, 120) + char(13) +
					'********************************************' + char(13) +
						left(isnull(b.bufferContents, ''), 500) + char(13) + char(13) +
					'********************************************' + char(13) +
					'Blockee locks: ' + char(13) +
					'********************************************' + char(13) +
						isnull(a.locks, '') + char(13) +
					'********************************************' + char(13) +
					'Blocker locks: ' + char(13) +
					'********************************************' + char(13) +
						isnull(b.locks, '')
					, 8000),
					1 as severity,
					'User ' + isnull(b.login, '') + ' (' + isnull(convert(varchar(20), b.spid), 'B') + ') ' +
						'began blocking in ' + isnull(a.dbName, '') + ' ' +
						'at ' + right(convert(varchar(20), isnull(b.lastBatchTime, ''), 120), 8) + '. ' as subject,
					1 as isBlocking
					from #processes a
					left outer join #processes b on a.blockedBy = b.spid
					where a.isBlocked = 1
						and a.blockedBy <> ''
						and a.ignoreSPID = 0
						and ISNULL(b.ignoreSPID, 0) = 0
						and (a.waitTime/1000) > @nBlockingSecondsThreshold
						--and abs(dateDiff(second, b.lastBatchTime, a.lastBatchTime)) >= @nBlockingSecondsThreshold

				-- if blocking is minor, then do not alert Critical
				if @@ROWCOUNT <= 2
					update #results set severity = 2 where isBlocking = 1 and severity = 1
			end
--		end

		-- for AppDb, if altering a view as a part of the normal morning process and the alter statement is causing a blocking chain, downgrade the alert
		if exists (select top 1 spid from #processes where (command like '%alter view%' or command like '%create view%') and (isBlocked = 1 or isBlocker = 1))
			and datePart(hour, getDate()) in (4, 5, 6, 7, 8)
		begin
			update #results set severity = 2 where isBlocking = 1 and severity = 1
		end

-- print 'wild processes'
		begin try

			-- wild
			insert into #results (message, severity, subject, isLongRunningProcess)
			select left('A process which belongs to ' + isnull(login, 'N/A') + ' ' +
					'(' + rtrim(isnull(hostname, '')) + ') ' +
					'is running wicked long in the ' + isnull(dbName, 'N/A') + ' database.' + char(13) + char(13) +
					'Current CPU: ' + convert(varchar(30), sum(convert(bigint, isnull(cpuTime, 0)))) + char(13) +
					'Current DISK: ' + convert(varchar(30), sum(convert(bigint, isnull(diskio, 0)))) + char(13) +

					'CPU Delta: ' +
						convert(varchar(30),
							convert(decimal(30,2),
								(
									convert(decimal(30,2), sum(convert(bigint, isnull(cpuTime, 0))) - sum(convert(bigint, isnull(lastCPU, 0)))) /
									convert(decimal(30,2),
										dateDiff(second,
											min(isnull(case when datePart(year, lastData) = 1900 or isnull(lastData, '') = '' then isnull(lastBatchTime, ymd) else lastData end, '')),
											ymd
											)
										)
									) / 60.00
								)
							) + '/min' + char(13) +

					'DISK Delta: ' +
						convert(varchar(30),
							convert(decimal(30,2),
								(
									convert(decimal(30,2), sum(convert(bigint, isnull(diskio, 0))) - sum(convert(bigint, isnull(lastDisk, 0)))) /
									convert(decimal(30,2),
										dateDiff(second,
											min(isnull(case when datePart(year, lastData) = 1900 or isnull(lastData, '') = '' then isnull(lastBatchTime, ymd) else lastData end, '')),
											ymd
											)
										)
									) / 60.00
								)
							) + '/min' + char(13) +

					'Runtime of this batch: ' +
						convert(varchar(30),
							convert(decimal(30,2),
								convert(decimal(30,2),
									dateDiff(second, isnull(lastBatchTime, ymd), ymd)
									) / 60.00
								)
							) + 'mins' + char(13) +

					'Current Batch: ' + convert(varchar(20), isnull(lastBatchTime, ''), 120) + char(13) +
					'Last Snap: ' + case when isnull(min(lastData), '') = '' then 'N/A' else convert(varchar(20), isnull(min(lastData), ''), 120) end + char(13) +

					'********************************************' + char(13) +
					'SPID ' + convert(varchar(20), isnull(SPID, 0)) + ' locks: ' + char(13) +
					'********************************************' + char(13) +
						isnull(locks, '') + char(13) +
					'********************************************' + char(13) +
					'Executing (' + rtrim(isnull(command, '')) + ') : ' + char(13) +
					'********************************************' + char(13) +
						isnull(buffercontents, '')
					, 8000) as message,

				-- weight the severity based on how long it's been running, and whether or not it's business hours
				case
					when @bIsOffHours = 1 and convert(decimal(30,2), convert(decimal(30,2), dateDiff(second, isnull(lastBatchTime, ymd), ymd)) / 60.00) > 45.00 then 1
					when @bIsOffHours = 0 and convert(decimal(30,2), convert(decimal(30,2), dateDiff(second, isnull(lastBatchTime, ymd), ymd)) / 60.00) > 15.00 then 1
					else 2
					end
					as severity,

				'User ' + isnull(login, 'N/A') + ' ' +
					'(' + convert(varchar(20), isnull(SPID, 0)) + ') ' +
					'started a wild process ' +
					'in ' + isnull(dbName, '') + ' ' +
					'at ' + right(convert(varchar(20), isnull(lastBatchTime, ''), 120), 8) + ' (' + convert(varchar(20), dateDiff(minute, lastBatchTime, ymd)) + 'm).'
					 as subject,
				1 as isLongRunningProcess
				from #processes
				where isWild = 1
					and ignoreSPID = 0
				group by login,
					dbname,
					command,
					buffercontents,
					lastBatchTime,
					hostname,
					SPID,
					locks,
					ymd
				having sum(convert(bigint, isnull(cpuTime, 0))) - sum(convert(bigint, isnull(lastCPU, 0))) > 0
					or sum(convert(bigint, isnull(diskio, 0))) - sum(convert(bigint, isnull(lastDisk, 0))) > 0
					or dateDiff(minute, lastBatchTime, ymd) >= 20
		end try
		begin catch
			insert into #results (message, severity, subject, isLongRunningProcess) values ('Very long running processes.', 1, 'Very long running process', 1)
			--insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'Error determining running processes resource utilization', @cSQLString, @nUkeyGroup)
		end catch

--print 'serial blocking'


-- 		-- serial blocking offenses
 		insert into #results (message, severity, subject, isBlocking)
		select left(
				'User ' + isnull(blockingUser, 'N/A') + ' (' + convert(varchar(20), isnull(blockingSPID, '')) + ') ' +
				'has been blocking in the last (' + convert(varchar(20), count(distinct ymd)) + ') polls.'
				, 8000) as message,
			2 as severity,
			'SPID ' + convert(varchar(20), isnull(blockingSPID, '')) + ' ' +
			'is blocking ' + convert(varchar(20), count(distinct blockedSPID)) + ' SPIDs ' +
			'in ' + isnull(databaseName, 'N/A') + ' ' +
			'at ' + right(convert(varchar(20), max(ymd), 120), 8) + '.' as subject,
			1 as isBlocking
			from (
				select rtrim(ltrim(substring(blockingSPID, charindex('(', blockingSpid) + 1, 99))) as blockingSPID,
					rtrim(ltrim(substring(blockingUser, charindex(' ', blockingUser), 99))) as blockingUser,
					rtrim(ltrim(left(databaseName, charindex(' ', databaseName)))) as databaseName,
					blockedSPID, ymd
					from (
						select
							rtrim(ltrim(left(subject, charindex(')', subject) - 1))) as blockingSPID,
							rtrim(ltrim(left(subject, charindex('(', subject) - 1))) as blockingUser,
							rtrim(ltrim(substring(subject, charindex('process in', subject) + 10, 50))) as databaseName,
							rtrim(ltrim(substring(subject, charindex('blocking spid', subject) + 14, 3))) as blockedSPID,
							ymd
							from (
								select subject, ymd
									from notificationLog (nolock)
									where isBlocking = 1
										and ymd >= dateAdd(hour, -1, getDate())
										and serverName = @cServerName
										and message not like '%has been blocking%'
										and subject like '%and is blocking spid%'
								union
								select subject, ymd
									from notificationLog_stage (nolock)
									where isBlocking = 1
										and ymd >= dateAdd(hour, -1, getDate())
										and serverName = @cServerName
										and message not like '%has been blocking%'
										and subject like '%and is blocking spid%'
								) a
						) a
				) a

			group by blockingSPID, blockingUser, databaseName
			having count(distinct ymd) >= 2 --or count(distinct blockedSPID) >= 2

--	END


	--*********************************************************************************************************************
	--*********************************************************************************************************************
	-- The job subsystem and associated procs all rely on the agent service being online.
	-- If the service is offline, lots of things will break so check for it first
	--*********************************************************************************************************************
	--*********************************************************************************************************************

	if (select top 1 isnull(isSQLAgentServiceRunning, 0) from dm_servers (nolock) where serverName = @cServerName) = 0
		insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'Job checks skipped. Agent is not running.', @cSQLString, @nUkeyGroup)
	else
	begin
		if not exists (select top 1 [name] from sysobjects where [name] = 'dm_serverjobs')
		begin
			create table dm_serverJobs (ukey int identity, ymd dateTime default getDate(), ukey_server int, jobName varchar(1000), job_id uniqueIdentifier, isEnabled bit default 1)
			create clustered index ix_serverJobs_ukey_server_jobID_jobName on dm_serverJobs (ukey, ukey_server, job_id, jobName) with fillfactor = 80
		end

		if not exists (select top 1 [name] from sysobjects where [name] = 'dm_serverJobSteps')
		begin
			create table dm_serverJobSteps (ukey int identity, ymd dateTime default getDate(), ukey_server int, ukey_job int, stepName varchar(1000), isEnabled bit default 1, stepCommand varchar(8000), stepNumber int)
			create clustered index ix_serverJobSteps_ukey_server_job_stepName on dm_serverJobSteps (ukey, ukey_server, ukey_job, stepName) with fillfactor = 80
		end

		if not exists (select top 1 [name] from sysobjects where [name] = 'jobHistory')
		begin
			create table jobHistory (ukey int identity, ymd dateTime default getDate(), ukey_job int, ukey_server int, jobOutcome varchar(8000), runningSeconds int, isSuccess bit default 1)
			create clustered index ix_jobHistory_ukey_server_job_ymd_outcome on jobHistory (ukey, ukey_server, ukey_job, ymd, jobOutcome) with fillfactor = 80
		end

		if not exists (select top 1 [name] from sysobjects where [name] = 'jobStepHistory')
		begin
			create table jobStepHistory (ukey int identity, ymd dateTime default getDate(), ukey_job int, ukey_server int, ukey_jobHistory int, ukey_jobStep int, stepOutcome varchar(8000), runningSeconds int, isSuccess bit default 1)
			create clustered index ix_jobStepHistory_ukey_server_job_jobHistory_step_ymd on jobStepHistory (ukey, ukey_server, ukey_job, ukey_jobHistory, ukey_jobStep, ymd) with fillfactor = 80
		end

		declare @dLastJobData dateTime

		set @dLastJobData = (select max(ymd) from jobHistory (nolock) where ukey_server = @nUkeyServer)

		-- if we have no job data, just look at today
		if isnull(@dLastJobData, '') = ''
			set @dLastJobData = convert(varchar(10), dateAdd(day, -2, getDate()), 120)
		else
			set @dLastJobData = dateAdd(hour, -12, @dLastJobData)

		set @cSQLString = '
			create procedure ' + @cProcedureName + '
			as
			begin
				-- jobs
				insert into #jobHistory (job_id, jobName, jobOutcome, runningSeconds, ymd, isSuccess, isEnabled)
				select *
					from openquery([' + @cServerName + '], ''
				select
					a.job_id,
					left(a.[name], 1000) as jobName,
					case when message not like ''''%the job succeeded%'''' then left(b.message, 8000) else '''''''' end as jobOutcome,

					right(convert(varchar(10), run_duration), 2) +
						left(right(''''000000'''' + convert(varchar(10), run_duration), 4), 2) * 60 +
						left(right(''''000000'''' + convert(varchar(10), run_duration), 6), 2) * 60 * 60 as runningSeconds,

					left(run_date, 4) + ''''-'''' +
						left(right(run_date, 4), 2) + ''''-'''' +
						right(run_date, 2) + '''' '''' +
						left(right(''''000000'''' + convert(varchar(20), run_time), 6), 2) + '''':'''' +
						left(right(right(''''000000'''' + convert(varchar(20), run_time), 6), 4), 2) + '''':'''' +
						right(right(''''000000'''' + convert(varchar(20), run_time), 6), 2) + ''''.000'''' as ymd,

					b.run_status as isSuccess,
					a.enabled as isEnabled

					from msdb.dbo.sysjobs a
					join msdb.dbo.sysjobhistory b on a.job_id = b.job_id
						and b.step_id = 0
					where left(run_date, 4) + ''''-'''' +
						left(right(run_date, 4), 2) + ''''-'''' +
						right(run_date, 2) + '''' '''' +
						left(right(''''000000'''' + convert(varchar(20), run_time), 6), 2) + '''':'''' +
						left(right(right(''''000000'''' + convert(varchar(20), run_time), 6), 4), 2) + '''':'''' +
						right(right(''''000000'''' + convert(varchar(20), run_time), 6), 2) + ''''.000'''' >= ''''' + convert(varchar(20), @dLastJobData, 120) + '''''
					order by a.job_id, b.run_date, right(''''000000'''' + convert(varchar(20), b.run_time), 6)'')

				-- steps
				insert into #jobStepHistory (job_id, jobName, stepName, stepOutcome, runningSeconds, ymd, isSuccess, stepCommand, stepNumber)
				select *
					from openquery([' + @cServerName + '], ''
				select
					a.job_id, left(a.[name], 1000) as jobName, left(b.step_name, 1000) as stepName,
					case when message not like ''''%the step succeeded%'''' then left(b.message, 8000) else '''''''' end as stepOutcome,

					right(convert(varchar(10), run_duration), 2) +
						left(right(''''000000'''' + convert(varchar(10), run_duration), 4), 2) * 60 +
						left(right(''''000000'''' + convert(varchar(10), run_duration), 6), 2) * 60 * 60 as runningSeconds,

					left(run_date, 4) + ''''-'''' +
						left(right(run_date, 4), 2) + ''''-'''' +
						right(run_date, 2) + '''' '''' +
						left(right(''''000000'''' + convert(varchar(20), run_time), 6), 2) + '''':'''' +
						left(right(right(''''000000'''' + convert(varchar(20), run_time), 6), 4), 2) + '''':'''' +
						right(right(''''000000'''' + convert(varchar(20), run_time), 6), 2) + ''''.000'''' as ymd,

					b.run_status as isSuccess,
					left(c.command, 8000),
					b.step_id

					from msdb.dbo.sysjobs a
					join msdb.dbo.sysjobhistory b on a.job_id = b.job_id
						and b.step_id <> 0
					join msdb.dbo.sysjobsteps c on a.job_id = c.job_id
						and b.step_id = c.step_id
					where left(run_date, 4) + ''''-'''' +
						left(right(run_date, 4), 2) + ''''-'''' +
						right(run_date, 2) + '''' '''' +
						left(right(''''000000'''' + convert(varchar(20), run_time), 6), 2) + '''':'''' +
						left(right(right(''''000000'''' + convert(varchar(20), run_time), 6), 4), 2) + '''':'''' +
						right(right(''''000000'''' + convert(varchar(20), run_time), 6), 2) + ''''.000'''' >= ''''' + convert(varchar(20), @dLastJobData, 120) + '''''
					order by a.job_id, b.run_date, b.run_time, b.step_id'')
			end'


		--set @cSQLString = '
		--	create procedure ' + @cProcedureName + '
		--	as
		--	begin
		--		-- jobs
		--		insert into #jobHistory (job_id, jobName, jobOutcome, runningSeconds, ymd, isSuccess, isEnabled)
		--		select
		--			a.job_id,
		--			left(a.[name], 1000) as jobName,
		--			case when message not like ''%the job succeeded%'' then left(b.message, 8000) else '''' end as jobOutcome,

		--			right(convert(varchar(10), run_duration), 2) +
		--				left(right(''000000'' + convert(varchar(10), run_duration), 4), 2) * 60 +
		--				left(right(''000000'' + convert(varchar(10), run_duration), 6), 2) * 60 * 60 as runningSeconds,

		--			left(run_date, 4) + ''-'' +
		--				left(right(run_date, 4), 2) + ''-'' +
		--				right(run_date, 2) + '' '' +
		--				left(right(''000000'' + convert(varchar(20), run_time), 6), 2) + '':'' +
		--				left(right(right(''000000'' + convert(varchar(20), run_time), 6), 4), 2) + '':'' +
		--				right(right(''000000'' + convert(varchar(20), run_time), 6), 2) + ''.000'' as ymd,

		--			b.run_status as isSuccess,
		--			a.enabled as isEnabled

		--			from [' + @cServerName + '].msdb.dbo.sysjobs a
		--			join [' + @cServerName + '].msdb.dbo.sysjobhistory b on a.job_id = b.job_id
		--				and b.step_id = 0
		--			where left(run_date, 4) + ''-'' +
		--				left(right(run_date, 4), 2) + ''-'' +
		--				right(run_date, 2) + '' '' +
		--				left(right(''000000'' + convert(varchar(20), run_time), 6), 2) + '':'' +
		--				left(right(right(''000000'' + convert(varchar(20), run_time), 6), 4), 2) + '':'' +
		--				right(right(''000000'' + convert(varchar(20), run_time), 6), 2) + ''.000'' >= ''' + convert(varchar(20), @dLastJobData, 120) + '''
		--			order by a.job_id, b.run_date, right(''000000'' + convert(varchar(20), b.run_time), 6)

		--		-- steps
		--		insert into #jobStepHistory (job_id, jobName, stepName, stepOutcome, runningSeconds, ymd, isSuccess, stepCommand, stepNumber)
		--		select
		--			a.job_id, left(a.[name], 1000) as jobName, left(b.step_name, 1000) as stepName,
		--			case when message not like ''%the step succeeded%'' then left(b.message, 8000) else '''' end as stepOutcome,

		--			right(convert(varchar(10), run_duration), 2) +
		--				left(right(''000000'' + convert(varchar(10), run_duration), 4), 2) * 60 +
		--				left(right(''000000'' + convert(varchar(10), run_duration), 6), 2) * 60 * 60 as runningSeconds,

		--			left(run_date, 4) + ''-'' +
		--				left(right(run_date, 4), 2) + ''-'' +
		--				right(run_date, 2) + '' '' +
		--				left(right(''000000'' + convert(varchar(20), run_time), 6), 2) + '':'' +
		--				left(right(right(''000000'' + convert(varchar(20), run_time), 6), 4), 2) + '':'' +
		--				right(right(''000000'' + convert(varchar(20), run_time), 6), 2) + ''.000'' as ymd,

		--			b.run_status as isSuccess,
		--			left(c.command, 8000),
		--			b.step_id

		--			from [' + @cServerName + '].msdb.dbo.sysjobs a
		--			join [' + @cServerName + '].msdb.dbo.sysjobhistory b on a.job_id = b.job_id
		--				and b.step_id <> 0
		--			join [' + @cServerName + '].msdb.dbo.sysjobsteps c on a.job_id = c.job_id
		--				and b.step_id = c.step_id
		--			where left(run_date, 4) + ''-'' +
		--				left(right(run_date, 4), 2) + ''-'' +
		--				right(run_date, 2) + '' '' +
		--				left(right(''000000'' + convert(varchar(20), run_time), 6), 2) + '':'' +
		--				left(right(right(''000000'' + convert(varchar(20), run_time), 6), 4), 2) + '':'' +
		--				right(right(''000000'' + convert(varchar(20), run_time), 6), 2) + ''.000'' >= ''' + convert(varchar(20), @dLastJobData, 120) + '''
		--			order by a.job_id, b.run_date, b.run_time, b.step_id
		--	end'

		if exists (select * from dbo.sysobjects where [name] = @cProcedurename)
			execute('drop procedure ' + @cProcedureName)

		begin try
			insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'Building job history', @cSQLString, @nUkeyGroup)
			exec sp_executeSQL @cSQLString
		end try
		begin catch
			set @cThisMessage = left('ERROR: ' + error_message(), 500)
			insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, @cThisMessage, @cSQLString, @nUkeyGroup)
		end catch

		if @bTesting = 1
			print @cSQLString

		if exists (select top 1 name from sysobjects where name = @cProcedureName)
		begin
			EXECUTE(@cProcedureName)
		end

		create index ix_tmp_jobHistory on #jobHistory (job_id, jobName) with fillfactor = 80
		create index ix_tmp_jobStepHistory on #jobStepHistory (job_id, stepNumber) with fillfactor = 80

		--*********************************************************************************************************************
		-- Add job data to local mart tables
		--*********************************************************************************************************************

		insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'Adding to local job tables', '', @nUkeyGroup)

		insert into dm_serverJobs (ukey_server, jobName, job_id, isEnabled, isCurrent)
		select distinct @nUkeyServer, a.jobName, a.job_id, a.isEnabled, 1
			from #jobHistory a
			left outer join dm_serverJobs b (nolock) on b.ukey_server = @nUkeyServer
				and b.jobName = a.jobName
				and a.job_id = b.job_id
			where b.ukey is null

		update dm_serverJobs with (rowlock)
			set isCurrent = 0
			from dm_serverJobs a
			left outer join #jobHistory b on a.jobName = b.jobName
				and a.job_id = b.job_id
			where a.ukey_server = @nUkeyServer
				and a.isCurrent = 1
				and b.job_id is null

		update dm_serverJobs with (rowlock)
			set isCurrent = 1
			from dm_serverJobs a
			join #jobHistory b on a.jobName = b.jobName
				and a.job_id = b.job_id
			where a.ukey_server = @nUkeyServer
				and a.isCurrent = 0

		insert into dm_serverJobSteps (ukey_server, ukey_job, stepName, stepCommand, stepNumber)
		select distinct @nUkeyServer, a.ukey, b.stepName, b.stepCommand, b.stepNumber
			from dm_serverJobs a
			join #jobStepHistory b on a.job_id = b.job_id
			left outer join dm_serverJobSteps c (nolock) on c.ukey_server = @nUkeyServer
				and a.ukey = c.ukey_job
				and b.stepNumber = c.stepNumber
			where a.ukey_server = @nUkeyServer
				and c.ukey is null

		update dm_serverJobSteps with (rowlock)
			set stepCommand = b.stepCommand,
				stepName = b.stepName
			from dm_serverJobSteps a
			join (
				select distinct b.ukey as ukey_job, a.stepNumber, a.stepName, a.stepCommand
					from #jobStepHistory a
					join dm_serverJobs b (nolock) on a.job_id = b.job_id
						and b.ukey_server = @nUkeyServer
				) b on a.ukey_job = b.ukey_job
					and a.stepNumber = b.stepNumber

		insert into jobHistory (ymd, ukey_job, ukey_server, jobOutcome, runningSeconds, isSuccess)
		select distinct a.ymd, b.ukey, @nUkeyServer, a.jobOutcome, a.runningSeconds, a.isSuccess
			from #jobHistory a
			join dm_serverJobs b (nolock) on a.job_id = b.job_id
				and a.jobName = b.jobName
				and b.ukey_server = @nUkeyServer
			left outer join jobHistory c (nolock) on b.ukey = c.ukey_job
				and c.ukey_server = @nUkeyServer
				and a.ymd = c.ymd
			where c.ukey is null

		update #jobStepHistory
			set ymd_jobRun = b.ymd
			from #jobStepHistory a
			join (
				select a.ukey, max(b.ymd) as ymd
					from #jobStepHistory a
					join #jobHistory b on a.job_id = b.job_id
						and b.ymd <= a.ymd
					group by a.ukey
				) b on a.ukey = b.ukey

		insert into jobStepHistory (ymd, ukey_job, ukey_server, ukey_jobHistory, ukey_jobStep, stepOutcome, isSuccess, runningSeconds)
		select a.ymd, c.ukey, @nUkeyServer, e.ukey, d.ukey, a.stepOutcome, a.isSuccess, a.runningSeconds
			from #jobStepHistory a
			join #jobHistory b on a.job_id = b.job_id
				and a.ymd_jobRun = b.ymd
			join dm_serverJobs c (nolock) on c.ukey_server = @nUkeyServer
				and a.job_id = c.job_id
				and b.jobName = c.jobName
			join dm_serverJobSteps d (nolock) on d.ukey_server = @nUkeyServer
				and d.ukey_job = c.ukey
				and d.stepName = a.stepName
			join jobHistory e (nolock) on b.ymd = e.ymd
				and e.ukey_server = @nUkeyServer
				and e.ukey_job = c.ukey
			left outer join jobStepHistory f (nolock) on a.ymd = f.ymd
				and f.ukey_server = @nUkeyServer
				and f.ukey_job = c.ukey
				and f.ukey_jobHistory = e.ukey
				and f.ukey_jobStep = d.ukey
			where f.ukey is null


		--*********************************************************************************************************************
		-- Running jobs
		--*********************************************************************************************************************

		-- exec master.dbo.xp_sqlagent_enum_jobs 1, ''
		-- SQL Server Express has no SQL Server Agent; its jobs run on SQL Free Agent (https://www.sqlfreeagent.com),
		-- whose Scheduler.dbo.pr_enumJobs returns the same columns as xp_sqlagent_enum_jobs
		declare @cEnumJobsProc varchar(100) = 'master.dbo.xp_sqlagent_enum_jobs'
		if (select top 1 serverVersion from dm_servers (nolock) where serverName = @cServerName) like '%Express Edition%'
			set @cEnumJobsProc = 'Scheduler.dbo.pr_enumJobs'

		set @cSQLString = '
			create procedure ' + @cProcedureName + '
			as
			begin
				insert into #runningJobs (job_id, last_run_date, last_run_time, next_run_date, next_run_time, next_run_schedule_id, requested_to_run,
					request_source, request_source_id, running, current_step, current_retry_attempt, state)
				select *
					from openquery([' + @cServerName + '],''set fmtonly off; exec ' + @cEnumJobsProc + ' 1, ''''''''  with result sets ((
						[job id] uniqueidentifier,
						[last run date] int,
						[last run time] varchar(6),
						[next run date] int,
						[next run time] varchar(6),
						[next run schedule id] int,
						[requested to run] int,
						[request source] int,
						[request source id] varchar(100),
						[running] int,
						[current step] int,
						[current retry attempt] int,
						[state] int
						))'') a

				create index ix_tmp_runningJobs on #runningJobs (job_id) with fillfactor = 80

				update #runningJobs
					set last_run_outcome = b.last_run_outcome
					from #runningJobs a
					join [' + @cServerName + '].msdb.dbo.sysjobservers b  on a.job_id = b.job_id

				update #runningJobs
					set jobName = isnull(left(rtrim(ltrim(b.name)), 200), '''')
					from #runningJobs a
					left outer join [' + @cServerName + '].msdb.dbo.sysjobs b  on a.job_id = b.job_id

				update #runningJobs
					set currentStepName = left(b.step_name, 200),
						currentStepText = left(b.command, 1000)
					from #runningJobs a
					join [' + @cServerName + '].msdb.dbo.sysjobsteps b on a.job_id = b.job_id
						and a.current_step = b.step_id
					where isnull(a.current_step, 0) > 0

			end'

		if exists (select * from dbo.sysobjects where [name] = @cProcedurename)
			execute('drop procedure ' + @cProcedureName)

		insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'Snapshot of all jobs', @cSQLString, @nUkeyGroup)

		begin try
			exec sp_executeSQL @cSQLString

			if @bTesting = 1
				print @cSQLString

			EXECUTE(@cProcedureName)
		end try
		begin catch
			insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'Error reading jobs data', error_message(), @nUkeyGroup)
		end catch

		update #runningJobs
			set job_id_char = dbo.fn_hex_to_char(job_id,16)

		update #runningJobs
			set Last_Run_Time = replicate('0', 6 - len(rtrim(Last_Run_Time))) + rtrim(ltrim(Last_Run_Time))
			where len(rtrim(Last_Run_Time)) < 6
		update #runningJobs
			set Next_Run_Time = replicate('0', 6 - len(rtrim(Next_Run_Time))) + rtrim(ltrim(Next_Run_Time))
			where len(rtrim(Next_Run_Time)) < 6

		update #runningJobs
			set ymd = convert(dateTime, left(last_run_date, 4) + '-' + left(right(last_run_date, 4), 2) + '-' + right(last_run_date, 2) + ' ' + left(last_run_time, 2) + ':' + left(right(Last_Run_Time, 4), 2) + ':' + right(Last_Run_Time, 2) + '.000')
			where left(last_run_date, 2) = '20'
		update #runningJobs
			set nextRun = convert(dateTime, left(Next_run_date, 4) + '-' + left(right(Next_run_date, 4), 2) + '-' + right(Next_run_date, 2) + ' ' + left(Next_run_time, 2) + ':' + left(right(Next_Run_Time, 4), 2) + ':' + right(Next_Run_Time, 2) + '.000')
			where left(Next_run_date, 2) = '20'

		-- For SP4, the JOBID is no longer in the programName field. Improvise.
		update #runningJobs
			set spidStartTime = b.spidStartTime
			from #runningJobs a
			join (
				select a.job_id, min(isnull(c.login_time, isnull(c.lastBatchTime, c.ymd))) as spidStartTime
					from #runningJobs a
					left outer join #processes c on c.programName like '%' + a.job_id_char + '%'
					group by a.job_id
				) b on a.job_id = b.job_id

		update #runningJobs
			set startTime = case
				-- kicked off by hand, we already know we didn't match to a running SPID and are likely an SP4 box
				when request_source = 4
					then getDate()

				-- normal case, fired on schedule
				when isnull(nextRun, getDate()) < getDate() and request_source <> 4 -- run on a schedule
					then nextRun

				-- for SP3 and down, the JOBID is in programname for SP_WHO2
				-- this case will code when jobs are fired programmatically or by hand
				when spidStartTime is not null
					then spidStartTime

				-- ymd=lastruntime
				-- only valid when the job is not running
				when running = 0
					then ymd

				else getDate()
				end

		update #runningJobs
			set startTime = null
			where startTime is not null
				and dateDiff(hour, startTime, getDate()) > 12

		update #runningJobs
			set minutesRunning = isnull(dateDiff(minute, startTime, getDate()), 0), secondsRunning = isnull(dateDiff(second, startTime, getDate()), 0)

		update #runningJobs
			set running = 0
			where abs(dateDiff(minute, startTime, getDate())) < 5
				or abs(dateDiff(minute, nextRun, getDate())) < 5

		-- now, let's get rid of anything that is not currently running
		delete from #runningJobs where running = 0

		set @nRowCount = (select count(*) from #runningJobs)

		insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, convert(varchar(20), @nRowCount) + ' running jobs', '', @nUkeyGroup)

		declare @cJobID varchar(200)
		set @cJobID = ''

		while exists (select top 1 job_id from #runningJobs where convert(varchar(200), job_id) > @cJobID and running = 1)
		begin
			select top 1
				@cJobID = job_id
				from #runningJobs
				where convert(varchar(200), job_id) > @cJobID
					and running = 1
				order by convert(varchar(200), job_id)

			set @cThisMessage = ''

			select top 3
				@cThisMessage = @cThisMessage +
					'<tr>' +
						'<td><b>' + isnull(b.stepName, 'N/A') + '</b></td>' +
						'<td align="center">' + convert(varchar(20), isnull(a.runningSeconds, 0)) + 's</td>' +
						'<td align="center">' + case when a.isSuccess = 1 then 'OK' else '<font color="red"><b>' + isnull(a.stepOutcome, 'N/A') end  + '</b></font></td>' +
						'<td align="center">' + isnull(convert(varchar(20), a.ymd, 120), 'N/A') + '</td>' +
					'</tr>'
				from jobStepHistory a (nolock)
				join dm_serverJobSteps b (nolock) on a.ukey_jobStep = b.ukey
					and a.ukey_job = b.ukey_job
					and b.ukey_server = @nUkeyServer
				join dm_serverJobs c (nolock) on b.ukey_job = c.ukey
					and a.ukey_job = c.ukey
					and c.ukey_server = @nUkeyServer
					and c.job_id = @cJobID
				where a.ukey_server = @nUkeyServer
				order by a.ymd desc

			set @cThisMessage =
				'<table width="100%" cellspacing="0" cellpadding="0"  border="0" style="font-family:Courier; font-size: x-small;">' +
					'<tr>' +
						'<th>Step</th><th>Runtime</th><th>Outcome</th><th>Start Time</th>' +
					'</tr>' +
					@cThisMessage +
				'</table>'

			update #runningJobs
				set runStatus = @cThisMessage
				where running = 1
					and job_id = @cJobID
		end

		--********************************************************************************************************
		--********************************************************************************************************
		-- Now, let's find any jobs that are running now and running longer than they should

		insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'Setting job properties', '', @nUkeyGroup)

		---- first, look at last weeks at exactly this time
		--update #runningJobs
		--	set expectedRunningSeconds = b.expectedRunningSeconds,
		--		maxRunningSeconds = b.maxRunningSeconds
		--	from #runningJobs a
		--	join (
		--		select b.job_id,
		--			avg(runningSeconds) as expectedRunningSeconds,
		--			max(runningSeconds) as maxRunningSeconds
		--			from jobHistory a (nolock)
		--			join dm_serverJobs b (nolock) on a.ukey_job = b.ukey
		--				and b.ukey_server = @nUkeyServer
		--			join #runningJobs c on b.job_id = c.job_id
		--			where a.ukey_server = @nUkeyServer
		--				and (
		--					a.ymd between dateAdd(week, -1, dateAdd(minute, -60, c.startTime)) and dateAdd(week, -1, dateAdd(minute, 60, c.startTime))
		--					or a.ymd between dateAdd(week, -2, dateAdd(minute, -60, c.startTime)) and dateAdd(week, -2, dateAdd(minute, 60, c.startTime))
		--					or a.ymd between dateAdd(week, -3, dateAdd(minute, -60, c.startTime)) and dateAdd(week, -3, dateAdd(minute, 60, c.startTime))
		--					or a.ymd between dateAdd(week, -4, dateAdd(minute, -60, c.startTime)) and dateAdd(week, -4, dateAdd(minute, 60, c.startTime))

		--					or dateAdd(second, runningSeconds, a.ymd) between dateAdd(week, -1, dateAdd(minute, -60, getDate())) and dateAdd(week, -1, dateAdd(minute, 60, getDate()))
		--					or dateAdd(second, runningSeconds, a.ymd) between dateAdd(week, -2, dateAdd(minute, -60, getDate())) and dateAdd(week, -2, dateAdd(minute, 60, getDate()))
		--					or dateAdd(second, runningSeconds, a.ymd) between dateAdd(week, -3, dateAdd(minute, -60, getDate())) and dateAdd(week, -3, dateAdd(minute, 60, getDate()))
		--					or dateAdd(second, runningSeconds, a.ymd) between dateAdd(week, -4, dateAdd(minute, -60, getDate())) and dateAdd(week, -4, dateAdd(minute, 60, getDate()))
		--					)
		--				-- added 2014/11/12 DJB
		--				and a.isSuccess = 1
		--			group by b.job_id
		--		) b on a.job_id = b.job_id

		---- if that didn't work, look at last few days at this time
		--update #runningJobs
		--	set expectedRunningSeconds = b.expectedRunningSeconds,
		--		maxRunningSeconds = b.maxRunningSeconds
		--	from #runningJobs a
		--	join (
		--		select b.job_id,
		--			avg(runningSeconds) as expectedRunningSeconds,
		--			max(runningSeconds) as maxRunningSeconds
		--			from jobHistory a (nolock)
		--			join dm_serverJobs b (nolock) on a.ukey_job = b.ukey
		--				and b.ukey_server = @nUkeyServer
		--			join #runningJobs c on b.job_id = c.job_id
		--			where a.ukey_server = @nUkeyServer
		--				and (
		--					a.ymd between dateAdd(day, -1, dateAdd(minute, -60, c.startTime)) and dateAdd(day, -1, dateAdd(minute, 60, c.startTime))
		--					or a.ymd between dateAdd(day, -2, dateAdd(minute, -60, c.startTime)) and dateAdd(day, -2, dateAdd(minute, 60, c.startTime))
		--					or a.ymd between dateAdd(day, -3, dateAdd(minute, -60, c.startTime)) and dateAdd(day, -3, dateAdd(minute, 60, c.startTime))
		--					or a.ymd between dateAdd(day, -4, dateAdd(minute, -60, c.startTime)) and dateAdd(day, -4, dateAdd(minute, 60, c.startTime))

		--					or dateAdd(second, runningSeconds, a.ymd) between dateAdd(day, -1, dateAdd(minute, -60, getDate())) and dateAdd(day, -1, dateAdd(minute, 60, getDate()))
		--					or dateAdd(second, runningSeconds, a.ymd) between dateAdd(day, -2, dateAdd(minute, -60, getDate())) and dateAdd(day, -2, dateAdd(minute, 60, getDate()))
		--					or dateAdd(second, runningSeconds, a.ymd) between dateAdd(day, -3, dateAdd(minute, -60, getDate())) and dateAdd(day, -3, dateAdd(minute, 60, getDate()))
		--					or dateAdd(second, runningSeconds, a.ymd) between dateAdd(day, -4, dateAdd(minute, -60, getDate())) and dateAdd(day, -4, dateAdd(minute, 60, getDate()))
		--					)
		--				-- added 2014/11/12 DJB
		--				and a.isSuccess = 1
		--			group by b.job_id
		--		) b on a.job_id = b.job_id
		--	where isnull(a.expectedRunningSeconds, 0) = 0

		---- and if there's nothing else, look at the last little while
		--update #runningJobs
		--	set expectedRunningSeconds = b.expectedRunningSeconds,
		--		maxRunningSeconds = b.maxRunningSeconds
		--	from #runningJobs a
		--	join (
		--		select b.job_id,
		--			avg(runningSeconds) as expectedRunningSeconds,
		--			max(runningSeconds) as maxRunningSeconds
		--			from jobHistory a (nolock)
		--			join dm_serverJobs b (nolock) on a.ukey_job = b.ukey
		--				and b.ukey_server = @nUkeyServer
		--			join #runningJobs c on b.job_id = c.job_id
		--			where a.ukey_server = @nUkeyServer
		--				and a.ymd >= dateAdd(hour, -2, c.startTime)
		--			group by b.job_id
		--		) b on a.job_id = b.job_id
		--	where isnull(a.expectedRunningSeconds, 0) = 0

		-- last resort - any history at all
		update #runningJobs
			set expectedRunningSeconds = b.expectedRunningSeconds,
				maxRunningSeconds = b.maxRunningSeconds
			from #runningJobs a
			join (
				select b.job_id,
					avg(runningSeconds) as expectedRunningSeconds,
					max(runningSeconds) as maxRunningSeconds
					from jobHistory a (nolock)
					join dm_serverJobs b (nolock) on a.ukey_job = b.ukey
						and b.ukey_server = @nUkeyServer
					where a.ukey_server = @nUkeyServer
						and a.ymd >= dateadd(day, -70, getDate())
					group by b.job_id
				) b on a.job_id = b.job_id
			where isnull(a.expectedRunningSeconds, 0) = 0


		--********************************************************************************************************
		--********************************************************************************************************
		-- We have expected runtime data now, so generate alerts

		-- try and ignore any system jobs
		delete from #runningJobs
			where jobName like '%distribution clean up%'
				or currentStepText like '%repl%'
				or currentStepText like '%sp_ms%'

		-- jobs that we have a history for
		insert into #results (message, severity, subject, isLongRunningJob)
		select distinct left(
				'Job [' + jobName + '], ' +
				'which usually runs in ' + isnull(convert(varchar(20), expectedRunningSeconds), '') + ' seconds, ' +
				'has been running for ' + convert(varchar(20), secondsRunning) + ' seconds. ' + char(13) + char(13) +
				'Start time: ' + convert(varchar(20), startTime, 120) + '<br>' +
				'Current Step: <b>' + isnull(a.currentStepName, 'N/A') + '</b><br>' +
				'Current Step Text: <br>' +
					'<div style="border: 1px; border-style: dashed; border-color: #bababa; font-family:Courier; font-size: x-small; margin: 0px; margin-left: 10px; padding: 5px;">' + isnull(a.currentStepText, 'N/A') + '</div><br>' +
				'<b>Status</b>: <br>' + isnull(runStatus, 'N/A')
				, 8000)	as message,
			-- if runtime > 2x, then it's a critical alert
			-- otherwise, sit on it
			case
				when secondsRunning > expectedRunningSeconds * 1.25 and minutesRunning > 60 then 2
				when secondsRunning > expectedRunningSeconds * 1.5 then 2
				else 3
				end as severity,
			'Job [' + isnull(rtrim(ltrim(jobName)), '') + '] has been running for more than ' + convert(varchar(20), convert(int, (minutesRunning/10)) * 10) + ' minutes.' as subject,
			1 as isLongRunningJob
			from #runningJobs a
			where secondsRunning > expectedRunningSeconds * 1.5
				and secondsRunning > 60
				-- should be at least 20% higher than the longest runtime we've observed
				and (secondsRunning > maxRunningSeconds * 1.2 or secondsRunning > 60*60*12)
				and expectedRunningSeconds > 0
				and convert(int, (minutesRunning/10)) > 0

		-- jobs that we do not have a history for
		-- this should be a rare case, only for new jobs
		insert into #results (message, severity, subject, isLongRunningJob)
		select distinct left(
				'Job [' + jobName + '], ' +
				'which has no runtime history, ' +
				'has been running for ' + convert(varchar(20), secondsRunning) + ' seconds. ' + char(13) + char(13) +
				'Start time: ' + convert(varchar(20), startTime, 120) + '<br>' +
				'Current Step: <b>' + isnull(a.currentStepName, 'N/A') + '</b><br>' +
				'Current Step Text: <br>' +
					'<div style="border: 1px; border-style: dashed; border-color: #bababa; font-family:Courier; font-size: x-small; margin: 0px; margin-left: 10px; padding: 5px;">' + isnull(a.currentStepText, 'N/A') + '</div><br>' +
				'<b>Status</b>: <br>' + isnull(runStatus, 'N/A')
				, 8000)	as message,
			-- if runtime > 2x, then it's a critical alert
			-- otherwise, sit on it
			2 as severity,
			'Job [' + isnull(rtrim(ltrim(jobName)), '') + '] has been running for more than ' + convert(varchar(20), convert(int, (minutesRunning/10)) * 10) + ' minutes.' as subject,
			1 as isLongRunningJob
			from #runningJobs a
			where secondsRunning > 60*5
				and isnull(expectedRunningSeconds, 0) = 0
				and convert(int, (minutesRunning/10)) > 0

		--********************************************************************************************************
		--********************************************************************************************************
		-- Job Failures

		-- maintenance plan failures, so we get the detailed message
		set @cSQLString = '
			create procedure ' + @cProcedureName + '
			as
			begin
				insert into #maintenancePlanFailures (job_id, activity, message, start_time, end_time, succeeded)
				select 	b.job_id,
					a.activity, a.message, a.start_time, a.end_time, a.succeeded
					from [' + @cServerName + '].msdb.dbo.sysdbmaintplan_history a
					join [' + @cServerName + '].msdb.dbo.sysdbmaintplan_jobs b on a.plan_id = b.plan_id
					where dateDiff(minute, end_time, getDate()) < ' + convert(varchar(20), @nMinutesBackToLook) + '
			end'

		if exists (select * from dbo.sysobjects where [name] = @cProcedurename)
			execute('drop procedure ' + @cProcedureName)

		begin try
			exec sp_executeSQL @cSQLString
		end try
		begin catch
			set @cThisMessage = left('ERROR: ' + error_message(), 500)
			insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, @cThisMessage, @cSQLString, @nUkeyGroup)
		end catch

		if exists (select top 1 name from sysobjects where name = @cProcedureName)
		begin
			EXECUTE(@cProcedureName)
		end

		-- first, identify failures of jobs
		declare @nUkeyJob int
		declare @dJobFailure dateTime
		set @nThisUkey = 0

		while exists (select top 1 ukey from #jobHistory (nolock) where isSuccess = 0 and ukey > @nThisUkey)
		begin
			set @cThisSubject = ''

			select top 1
				@nThisUkey = a.ukey,
				@nUkeyJob = b.ukey,
				@dJobFailure = a.ymd,
				@cThisMessage = 'Job ' + b.jobName + ' failed at ' + convert(varchar(20), a.ymd, 120) + '.<br>' +
					'Message: ' + isnull(a.jobOutcome, 'N/A') + '<br>' +
					'Runtime: ' + convert(varchar(20), isnull(a.runningSeconds, 0)) + 's<br>',
				@cThisSubject = left('Job ' + b.jobName + ' failed at ' + convert(varchar(20), a.ymd, 120) + '.', 300),
				@cJobName = b.jobName
				from #jobHistory a (nolock)
				join dm_serverJobs b (nolock) on a.job_id = b.job_id
					and b.ukey_server = @nUkeyServer
				--join jobHistory c (nolock) on b.ukey = c.ukey_job
				--	and c.ukey_server = @nUkeyServer
				--	and a.ymd = c.ymd
				where a.isSuccess = 0
					and a.ukey > @nThisUkey


			set @cThisMessage = @cThisMessage +
				'<table width="100%" cellspacing="0" cellpadding="0"  border="0" style="font-family:Courier; font-size: x-small;">' +
					'<tr>' +
						'<th>Step</th><th>Runtime</th><th>Outcome</th><th>Start Time</th>' +
					'</tr>'

			select top 20
				@cThisMessage = @cThisMessage +
					'<tr>' +
						'<td><b>' + isnull(b.stepName, 'N/A') + '</b></td>' +
						'<td align="center">' + convert(varchar(20), isnull(a.runningSeconds, 0)) + 's</td>' +
						'<td align="center">' + case when a.isSuccess = 1 then 'OK' else '<font color="red"><b>' + isnull(a.stepOutcome, 'N/A') end  + '</b></font></td>' +
						'<td align="center">' + isnull(convert(varchar(20), a.ymd, 120), 'N/A') + '</td>' +
					'</tr>'
				from jobStepHistory a (nolock)
				join dm_serverJobSteps b (nolock) on a.ukey_jobStep = b.ukey
					and a.ukey_job = b.ukey_job
					and b.ukey_server = @nUkeyServer
				join dm_serverJobs c (nolock) on b.ukey_job = c.ukey
					and a.ukey_job = c.ukey
					and c.ukey_server = @nUkeyServer
					and c.ukey = @nUkeyJob

				join jobHistory d (nolock) on d.ukey_job = @nUkeyJob
					and d.ukey_server = @nUkeyServer
					and d.ymd = @dJobFailure
					and a.ukey_jobHistory = d.ukey

				where a.ukey_server = @nUkeyServer
				order by a.ymd desc, a.ukey desc

			set @cThisMessage = @cThisMessage + '</table>'

			select
				@nNumSuccess = sum(case when a.isSuccess = 1 then 1 else 0 end),
				@nNumFailure = sum(case when a.isSuccess = 0 then 1 else 0 end)
				from jobHistory a (nolock)
				where a.ukey_server = @nUkeyServer
					and a.isSuccess = 0
					and a.ukey_job = @nUkeyJob
					and a.ymd >= dateAdd(minute, -30, getDate())

			-- if this job has failed more than once in the last 30 minutes, change alert style
			if (isnull(@nNumSuccess, 0) = 0 and isnull(@nNumFailure, 0) > 1)
			begin

				set @dLastSuccess = (
					select max(a.ymd)
						from jobHistory a (nolock)
						where a.ukey_server = @nUkeyServer
							and a.ukey_job = @nUkeyJob
							and a.isSuccess = 1
							and a.ymd >= dateAdd(day, -1, getDate())
					)

				set @dLastFailure = (
					select max(a.ymd)
						from jobHistory a (nolock)
						where a.ukey_server = @nUkeyServer
							and a.ukey_job = @nUkeyJob
							and a.isSuccess = 0
							and a.ymd >= dateAdd(day, -1, getDate())
					)

				if @dLastFailure > @dLastSuccess
					or @dLastSuccess is null
				begin
					-- it has been failing repeatedly, and continues to fail

					set @cThisSubject = 'Job ' + @cJobName + ' failing at ' + convert(varchar(20), dbo.fn_returnTimeBlock(@dJobFailure), 120)
					set @cThisMessage = 'Job ' + @cJobName + ' is failing. <br>' +
						'Failures: ' + isnull(convert(varchar(20), @nNumFailure), 'N/A') + '<br>' +
						'Successes: ' + isnull(convert(varchar(20), @nNumSuccess), 'N/A') + '<br>' +
						'Last Failure: ' + isnull(convert(varchar(20), @dLastFailure, 120), 'N/A') + '<br>' +
						'Last Success: ' + isnull(convert(varchar(20), @dLastSuccess, 120), 'N/A') + '<br>' +
						replicate('=', 20) + '<br>'

					select @cThisMessage = @cThisMessage +
						'==<b>' + isnull(b.stepName, 'N/A') + '</b> @ ' + isnull(convert(varchar(20), a.ymd, 120), 'N/A') + ' <br>' +
							'Runtime: ' + convert(varchar(20), isnull(a.runningSeconds, 0)) + 's<br>' +
							'Outcome: ' + case when a.isSuccess = 1 then 'OK' else isnull(a.stepOutcome, 'N/A') end + '<br>' +
							case when a.isSuccess = 1 then '' else 'Step Text:' + isnull(b.stepCommand, 'N/A') end + '<br>'
						from jobStepHistory a (nolock)
						join dm_serverJobSteps b (nolock) on a.ukey_jobStep = b.ukey
							and b.ukey_server = @nUkeyServer
							and b.ukey_job = @nUkeyJob
						where a.ukey_server = @nUkeyServer
							and a.ymd > @dLastSuccess
							and a.isSuccess = 0
--							and a.ukey_jobHistory = @nThisUkey
							and a.ukey_job = @nUkeyJob
						order by a.ymd

					--if @cThisMessage like '%The transaction log for database % is full%'
					--begin
					--	-- the job failed because a drive is full or a database could not grow

					--	set @cThisSubject = 'Drive out of space'
					--	set @cThisMessage = ''

					--end

					insert into #results (ymd, subject, message, severity, isJobFailure) values (@dJobFailure, @cThisSubject, @cThisMessage, case when isnull(@cJobName, '') = 'AppDb - Synchronize' and not (isnull(@nNumFailure, 0) <= 2 and left(@cServerName, 3) in ('AMS', 'LHR')) then 1 else 2 end, 1)

					delete from #jobStepHistory where job_id in (select job_id from #jobHistory where ukey = @nThisUkey)
					delete from #jobHistory where job_id in (select job_id from #jobHistory where ukey = @nThisUkey)
				end
				else
				begin
					-- it had failed repeatedly, and is now succeeding
					delete from #jobStepHistory where job_id in (select job_id from #jobHistory where ukey = @nThisUkey)
					delete from #jobHistory where job_id in (select job_id from #jobHistory where ukey = @nThisUkey)
				end
			end
			else
			begin

				--select @cThisMessage = @cThisMessage + '<br><br>' +
				--	'<table border="0"><tr><th colspan="3">' + isnull(b.stepName, 'N/A') + '</th></tr>' +
				--		'<tr><td width="10px"></td><td>Start Time:</td><td>' + convert(varchar(20), a.ymd, 120) + ' </td></tr>' +
				--		'<tr><td></td><td>Runtime   :</td><td>' + convert(varchar(20), isnull(a.runningSeconds, 0)) + 's</td></tr>' +
				--		'<tr><td></td><td>Outcome   :</td><td>' + case when a.isSuccess = 1 then 'OK' else isnull(a.stepOutcome, 'N/A') end + '</td></tr>' +
				--		case when a.isSuccess = 1
				--			then ''
				--			else '<tr><td></td><td>Step Text:</td><td>' + isnull(b.stepCommand, 'N/A') end + '</td></tr></table>'
				--	from jobStepHistory a (nolock)
				--	join dm_serverJobSteps b (nolock) on a.ukey_jobStep = b.ukey
				--		and b.ukey_server = @nUkeyServer
				--		and b.ukey_job = @nUkeyJob
				--	where a.ukey_server = @nUkeyServer
				--		and a.ukey_jobHistory = @nThisUkey
				--		and a.ukey_job = @nUkeyJob
				--	order by a.ymd

				insert into #results (ymd, subject, message, severity, isJobFailure) values (@dJobFailure, @cThisSubject, @cThisMessage, case when isnull(@cJobName, '') = 'AppDb - Synchronize' then 1 else 2 end, 1)
			end
		end

		-- create table #jobStepHistory (ukey int identity, job_id uniqueIdentifier, jobName varchar(1000), stepName varchar(1000), stepOutcome varchar(8000), runningSeconds int, ymd dateTime, isSuccess bit, ymd_jobRun dateTime, stepCommand varchar(8000), stepNumber int)

		-- identify all the steps that have failed, where the job itself succeeeded
		-- we need to compile the results of possibly multiple step failure records
		select distinct job_id, stepNumber, a.ymd, IDENTITY(int) as ukey
			into #failedSteps
			from #jobStepHistory a
			where a.isSuccess = 0
				and a.job_id not in (
					select distinct job_id
						from #jobHistory (nolock)
						where isSuccess = 0
					)

		if @@ROWCOUNT > 0
		begin
			declare @nJobStep int
			declare @cStepCommand varchar(8000)

			set @cJobID = ''
			set @nJobStep = 0
			set @nThisUkey = 0
			set @dJobFailure = ''

			while exists (select top 1 ukey from #failedSteps where ukey > @nThisUkey)
			begin
				select top 1
					@nThisUkey = ukey,
					@cJobID = job_id,
					@nJobStep = stepNumber,
					@dJobFailure = ymd
					from #failedSteps
					where ukey > @nThisUkey
					order by ukey

				set @cThisSubject = ''
				set @cThisMessage = ''
				set @cStepCommand = ''

				select top 1
					@cThisSubject = left('Job step ' + b.stepName + ' of job ' + a.jobName + ' failed at ' + convert(varchar(20), @dJobFailure, 120) + '.', 300),
					@cStepCommand = b.stepCommand
					from dm_serverJobs a (nolock)
					join dm_serverJobSteps b (nolock) on a.ukey_server = b.ukey_server
						and a.ukey = b.ukey_job
					where a.job_id = @cJobID
						and a.ukey_server = @nUkeyServer
						and b.stepNumber = @nJobStep

				set @cThisMessage = @cThisSubject + '<br>'

				select @cThisMessage = @cThisMessage +
					'Message: ' + isnull(stepOutcome, 'N/A') + '<br>' +
					'Runtime: ' + convert(varchar(20), isnull(runningSeconds, 0)) + 's<br>' +
					'===========<br>'
					from (
						select top 500 *
							from #jobStepHistory
							where job_id = @cJobID
								and stepNumber = @nJobStep
								and ymd = @dJobFailure
							order by ukey
						) a

				set @cThisMessage = @cThisMessage + '<br><br>' + 'Text: ' + @cStepCommand

				if @bTesting = 1
					print @cThisSubject

				if @bTesting = 1
					print @cThisMessage

				insert into #results (ymd, subject, message, severity, isJobFailure) values (@dJobFailure, @cThisSubject, @cThisMessage, 2, 1)
			end
		end

		drop table #failedSteps

		---- then, identify failures of steps where the job succeeded
		--insert into #results (ymd, subject, message, severity, isJobFailure)
		--select
		--	a.ymd,
		--	left('Job step ' + c.stepName + ' of job ' + b.jobName + ' failed at ' + convert(varchar(20), a.ymd, 120) + '.', 300),
		--	'Job step ' + c.stepName + ' of job ' + b.jobName + ' failed at ' + convert(varchar(20), a.ymd, 120) + '.<br>' +
		--		'Message: ' + isnull(a.stepOutcome, 'N/A') + '<br>' +
		--		'Runtime: ' + convert(varchar(20), isnull(a.runningSeconds, 0)) + 's<br>' +
		--		'Text   : ' + isnull(c.stepCommand, ''),
		--	2, 1
		--	from #jobStepHistory a (nolock)
		--	join dm_serverJobs b (nolock) on a.job_id = b.job_id
		--		and b.ukey_server = @nUkeyServer
		--	join dm_serverJobSteps c (nolock) on a.stepNumber = c.stepNumber
		--		and b.ukey = c.ukey_job
		--		and c.ukey_server = @nUkeyServer
		--	where a.isSuccess = 0
		--		and a.job_id not in (
		--			select distinct job_id
		--				from #jobHistory (nolock)
		--				where isSuccess = 0
		--			)


--		-- now, set in the better failure description for MP failures
--		update a
--			set a.message = left(
--					a.message + char(13) +
--					'Step "' + isnull(c.activity, 'N/A') + '" ' + case when c.succeeded <> 1 then 'failed' else 'succeeded' end + ': ' + char(13) + c.message + char(13) + char(13)
--					, 8000)
--			from #jobHistory a
--			join #maintenancePlanFailures c on a.job_id = c.job_id
--				and c.start_time >= a.startTime
--				and c.start_time <= a.failureTime


	end



	--*********************************************************************************************************************
	-- Drive space
	--*********************************************************************************************************************

	begin try
		set @cSQLString = '
			create procedure ' + @cProcedureName + '
			as
			begin
				INSERT #drives (driveLetter, freeSpace)
				select *
					from openQuery([' + @cServerName + '], ''SET FMTONLY OFF EXEC master.dbo.xp_fixeddrives with result sets ((drive varchar(100), [mb free] int))'')

			end'

		if exists (select * from dbo.sysobjects where [name] = @cProcedurename)
			execute('drop procedure ' + @cProcedureName)

		insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'Drive space', @cSQLString, @nUkeyGroup)
		exec sp_executeSQL @cSQLString

		if @bTesting = 1
			print @cSQLString
		EXECUTE(@cProcedureName)

		update #drives
			set freeSpace = (freeSpace / 10) * 10
	end try
	begin catch
		insert into notification..notificationLog_stage (serverName, subject, message, severity) values (@cServerName, 'pr_examineServer - xp_fixedDrives - error', error_message(), 2)
	end catch

	insert into drivespaceLog (serverName, driveLetter, driveSpace)
	select @cServerName, driveLetter, freeSpace
		from #drives

	-- for any drive letter not yet included, add a record
	insert into dm_drivespaceThresholds (ukey_server, driveLetter, lowSpaceThreshold)
	select @nUkeyServer, a.driveLetter, c.lowSpaceThreshold
		from #drives a
		left outer join dm_drivespaceThresholds b (nolock) on b.ukey_server = @nUkeyServer
			and a.driveLetter = b.driveLetter
		join dm_servers c (nolock) on c.ukey = @nUkeyServer
		where b.ukey is null

	select identity(int) as ukey, @cServerName as serverName, a.driveLetter, a.freeSpace as driveSpace, d.lowSpaceThreshold, @nUkeyServer as ukey_server
		into #drivespaceAlerts
		from #drives a
		join dm_drivespaceThresholds d (nolock) on d.ukey_server = @nUkeyServer
			and a.freeSpace <= d.lowSpaceThreshold
			and a.driveLetter = d.driveLetter

	insert into #results (severity, subject, message, isDriveSpace)
	select
		case when c.isProduction = 1 then 1 else 2 end,
		'Drive ' + isnull(a.driveLetter, 'N/A') + ' is down to ' + convert(varchar(100), a.driveSpace) + 'mb free.' as subject,
		'Drive ' + isnull(a.driveLetter, 'N/A') + ' is down to ' + convert(varchar(100), a.driveSpace) + 'mb free at ' + convert(varchar(20), getDate(), 120) + '. Threshold is defined as ' + convert(varchar(100), a.lowSpaceThreshold) + 'mb.' as message,
		1
		from #drivespaceAlerts a
		join dm_servers b (nolock) on a.ukey_server = b.ukey
		join dm_serverGroups c (nolock) on b.ukey_group = c.ukey

	if @@ROWCOUNT > 0
	begin
		update #results set severity = 3 where [message] like '%The transaction log for database % is full%' or [message] like '%there is not enough space on the disk%'
	end

	drop table #drivespaceAlerts

	--*********************************************************************************************************************
	-- Replication errors
	--*********************************************************************************************************************

	truncate table #junkString

	set @cSQLString = '
		create procedure ' + @cProcedureName + '
		as
		begin

			if exists (select [name] from [' + @cServerName + '].master.dbo.sysdatabases where [name] = ''distribution'')
				select ''YES''
			else
				select ''NO''
		end'

	if exists (select * from dbo.sysobjects where [name] = @cProcedurename)
		execute('drop procedure ' + @cProcedureName)

	if @bTesting = 1
		print @cSQLString

	exec sp_executeSQL @cSQLString

	insert into #junkString (results)
	EXECUTE(@cProcedureName)

	if (select count(*) from #junkString where results = 'YES') = 1
	begin

		set @cSQLString = '
			create procedure ' + @cProcedureName + '
			as
			begin
				select 1,
					''Replication error #'' + isnull(convert(varchar(20), error_id), ''N/A'') + '' occured at '' + convert(varchar(20), [time], 120) as subject,
					''Replication error #'' + isnull(convert(varchar(20), error_id), ''N/A'') + '' occured at '' + convert(varchar(20), [time], 120) + '': '' + char(13) +
						''Name  : '' + b.[name] + char(13) +
						''Publication  : '' + b.publication + char(13) +
						''Publisher DB : '' + b.publisher_db + char(13) +
						''Subscrber DB : '' + b.subscriber_db + char(13) +
						''Message      : '' + isnull(comments, ''N/A'')
						as message
					from [' + @cServerName + '].distribution.dbo.msdistribution_history a
					join [' + @cServerName + '].distribution.dbo.msdistribution_agents b on a.agent_id = b.id
					where [time] >= dateAdd(hour, -1, getDate())
						and error_id <> 0
				union
				select 1,
					''Replication error #'' + isnull(convert(varchar(20), error_code), ''N/A'') + '' occured at '' + convert(varchar(20), [time], 120) as subject,
					''Replication error #'' + isnull(convert(varchar(20), error_code), ''N/A'') + '' occured at '' + convert(varchar(20), [time], 120) + '': '' + char(13) + convert(varchar(1000), error_text) as message
					from [' + @cServerName + '].distribution.dbo.msrepl_errors a
					where [time] >= dateAdd(hour, -1, getDate())
			end'

		insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'Replication errors', @cSQLString, @nUkeyGroup)

		if exists (select * from dbo.sysobjects where [name] = @cProcedurename)
			execute('drop procedure ' + @cProcedureName)

		if @bTesting = 1
			print @cSQLString

		begin try
			exec sp_executeSQL @cSQLString
		end try
		begin catch
			set @cThisMessage = left('ERROR: ' + error_message(), 500)
			insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, @cThisMessage, @cSQLString, @nUkeyGroup)
		end catch

		begin try
			insert into #results (severity, subject, message)
			EXECUTE(@cProcedureName)
		end try
		begin catch
			set @cThisMessage = left('ERROR: ' + error_message(), 500)
			insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, @cThisMessage, @cSQLString, @nUkeyGroup)
		end catch

	end
	else
		insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'No replication found', @cSQLString, @nUkeyGroup)

	--*********************************************************************************************************************
	-- Log file size, and detailed database performance stats
	--*********************************************************************************************************************

	-- only check this once per hour

	set @dLastCheck = (select max(ymd) from databaseFileSizeLog (nolock) where serverName = @cServerName)

	if isnull(@dLastCheck, '') = '' or dateDiff(minute, @dLastCheck, getDate()) > 60 or suser_sname() = 'sa'
	begin

		set @cSQLString = '
				create procedure ' + @cProcedureName + '
				as
				begin
						insert into #fileSizes (dbname, objectName, fileName, size, fileID)
				'

		-- at times, especially on LS destination servers we hit a "in the middle of a restore" error, but there doesn't
		-- seem to be a way to non-destructively lock a DB
		set @cThisDatabase = ''
		while exists (select top 1 * from #databaseNames where dbName > @cThisDatabase and dbName not in ('master', 'model', 'msdb', 'northwind') )
		begin
			select top 1 @cThisDatabase = dbName
				from #databaseNames
				where dbName > @cThisDatabase
					and dbName not in ('master', 'model', 'msdb', 'northwind')
				order by dbName

			if @cSQLString = ''
				set @cSQLString = '
						create procedure ' + @cProcedureName + '
						as
						begin
								insert into #fileSizes (dbname, objectName, fileName, size, fileID)
						'

			set @cSQLString = @cSQLString + '
	SELECT ''' + @cThisDatabase + ''', left(name, 100) collate SQL_Latin1_General_CP1_CI_AS , left(fileName, 100) collate SQL_Latin1_General_CP1_CI_AS , ([size]*8)/1024, fileID
	FROM [' + @cServerName + '].[' + @cThisDatabase + '].dbo.sysfiles
	union'

			if len(@cSQLString) > 3500
			begin
				if right(@cSQLString, 5) = 'union'
					set @cSQLString = left(@cSQLString, len(@cSQLString) - 5)

				set @cSQLString = @cSQLString + '
		end'

				if exists (select * from dbo.sysobjects where [name] = @cProcedurename)
					execute('drop procedure ' + @cProcedureName)

				insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'Log size: File sizes', @cSQLString, @nUkeyGroup)

				begin try
					exec sp_executeSQL @cSQLString
				end try
				begin catch
					set @cThisMessage = left('ERROR: ' + error_message(), 500)
					insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, @cThisMessage, @cSQLString, @nUkeyGroup)
				end catch

				if @bTesting = 1
					print @cSQLString

				if exists (select top 1 name from sysobjects where name = @cProcedureName)
				begin
					begin try
						EXECUTE(@cProcedureName)
					end try
					begin catch
						set @cThisMessage = 'ERROR: ' + error_message()
						insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, @cThisMessage, @cSQLString, @nUkeyGroup)
					end catch
				end

				set @cSQLString = ''
			end
		end

		if @cSQLString <> ''
		begin
			if right(@cSQLString, 5) = 'union'
				set @cSQLString = left(@cSQLString, len(@cSQLString) - 5)

			set @cSQLString = @cSQLString + '
	end'

			if exists (select * from dbo.sysobjects where [name] = @cProcedurename)
				execute('drop procedure ' + @cProcedureName)

			insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'Log size: File sizes', @cSQLString, @nUkeyGroup)

			begin try
				exec sp_executeSQL @cSQLString
			end try
			begin catch
				set @cThisMessage = left('ERROR: ' + error_message(), 500)
				insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, @cThisMessage, @cSQLString, @nUkeyGroup)
			end catch

			if @bTesting = 1
				print @cSQLString

			begin try
				EXECUTE(@cProcedureName)
			end try
			begin catch
				set @cThisMessage = 'ERROR: ' + error_message()
				insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, @cThisMessage, @cSQLString, @nUkeyGroup)
			end catch

		end

		update #fileSizes
			set isLog = 1
			where objectName like '%.ldf%' or fileName like '%.ldf%'

		insert into databaseFileSizeLog (serverName, dbname, objectname, [fileName], [size], isLog, fileID)
		select @cServername, dbName, objectName, [fileName], [size], isLog, fileID
			from #fileSizes

		insert into #results (message, severity, subject)
		select 'TEMPDB is currently ' + convert(varchar(20), tempdbSize) + 'mb. <br>' +
				'The largest user database is ' +  convert(varchar(20), maxSize) + 'mb. <br>' +
				'Total user database size is ' +  convert(varchar(20), otherSize) + 'mb. <br>',
			3 as severity,
			'TEMPDB is currently ' + convert(varchar(20), tempdbSize) + 'mb.'
			from (
				select
					convert(decimal(10,2), sum(case when dbName = 'tempdb' then size else 0 end)) as tempdbSize,
					convert(decimal(10,2), max(case when dbName not in ('tempdb', 'master', 'model', 'msdb') then size else 0 end)) as maxSize,
					convert(decimal(10,2), sum(case when dbName not in ('tempdb', 'master', 'model', 'msdb') then size else 0 end)) as otherSize
					from (
						select dbName, sum(size) as size
							from #fileSizes
							where dbname is not null
							group by dbName
						) a
				) a
			where tempdbSize > maxSize
				and tempdbSize > 5000

		if (select isnull(checkLogFileSize, 0) from dm_servers (nolock) where ukey = @nUkeyServer) = 1
		begin
			insert into #results (message, severity, subject, isLogSize)
			select 'Database ' + isnull(rtrim(dbName), '' ) + ' ' +
					'log file size (' + convert(varchar(20), logSize) + 'mb) ' +
					'has grown beyond the data file size (' + convert(varchar(20), dataSize) + 'mb)',
				3 as severity,
				'Log file size in ' + isnull(rtrim(dbName), '' ) + '.',
				1 as isLogSize
				from (
					select isnull(dbName, 'N/A') as dbName,
						convert(decimal(10,2), sum(case when isLog = 0 then size else 0 end)) as dataSize,
						convert(decimal(10,2), sum(case when isLog = 1 then size else 0 end)) as logSize
						from #fileSizes
						group by dbName
					) a
				where logSize > dataSize * 1.5
					and logSize > 15000
		end

		-- for MSDE, watch the 2gb file size limit
		insert into #results (message, severity, subject, isLogSize)
		select 'Database ' + isnull(rtrim(dbName), '' ) + ' ' +
				'size (' + convert(varchar(20), totalSize) + 'mb) ' +
				'is about to reach the MSDE cap of 2000mb.',
			2 as severity,
			'Database ' + isnull(rtrim(dbName), '' ) + ' is about to reach MSDE limits.',
			1 as isLogSize
			from (
				select dbName,
					sum([size]) as totalSize
					from #fileSizes
					where isLog = 0
					group by dbname
				) a
			where totalSize >= 1800
				and @cVersion like '%desktop engine%'

		--*********************************************************************************************************
		-- here we scan for DB performance stats

		create table #performanceStats (
			[database_id] [int] NOT NULL,
			[file_id] [smallint] NOT NULL,
			[sample_ms] [bigint] NOT NULL,
			[num_of_reads] [bigint] NOT NULL,
			[num_of_bytes_read] [bigint] NOT NULL,
			[io_stall_read_ms] [bigint] NOT NULL,
			[num_of_writes] [bigint] NOT NULL,
			[num_of_bytes_written] [bigint] NOT NULL,
			[io_stall_write_ms] [bigint] NOT NULL,
			[io_stall] [bigint] NOT NULL,
			[size_on_disk_bytes] [bigint] NOT NULL,
			[file_handle] [varbinary](8) NOT NULL,
			databaseName varchar(500)
			)


		create table #serverStartDate (startDate dateTime)

		declare @dServerStartDate dateTime
		declare @dLastFileData dateTime

		set @cSQLString = '
			create procedure ' + @cProcedureName + '
			as
			begin
				insert into #performanceStats
				select * from openquery([' + @cServerName + '], ''select [database_id], [file_id], [sample_ms], [num_of_reads], [num_of_bytes_read], [io_stall_read_ms], [num_of_writes], [num_of_bytes_written], [io_stall_write_ms], [io_stall], [size_on_disk_bytes], [file_handle], db_name(database_id) as databaseName from sys.dm_io_virtual_file_stats(null, null)'')
				'

		--if @cVersion like '%sql server 2008%' or @cVersion like '%sql server 2012%' or @cVersion like '%sql server 2014%' or @cVersion like '%sql server 2016%'
		--begin
			set @cSQLString = @cSQLString + '
				insert into #serverStartDate
				select *
					from openQuery([' + @cServerName + '], ''SELECT sqlserver_start_time FROM sys.dm_os_sys_info'')
				'
		--end

		set @cSQLString = @cSQLString + '
			end'

		if exists (select * from dbo.sysobjects where [name] = @cProcedurename)
			execute('drop procedure ' + @cProcedureName)

		insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'DB Performance Stats', @cSQLString, @nUkeyGroup)

		begin try
			exec sp_executeSQL @cSQLString
		end try
		begin catch
			set @cThisMessage = left('ERROR: ' + error_message(), 500)
			insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, @cThisMessage, @cSQLString, @nUkeyGroup)
		end catch

		if @bTesting = 1
			print @cSQLString

		begin try
			EXECUTE(@cProcedureName)
		end try
		begin catch
			set @cThisMessage = 'ERROR: ' + error_message()
			insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, @cThisMessage, @cSQLString, @nUkeyGroup)
		end catch

		set @dServerStartDate = (select top 1 startDate from #serverStartDate)

		set @dLastFileData = (select MAX(ymd) from databaseFileSizeLog (nolock) where serverName = @cServerName)

--select * from #serverStartDate
--select * from #performanceStats
--select top 10 * from databaseFileSizeLog


		insert into filePerformance (ukey_server, serverName, databaseName, fileName, file_id,  sample_ms, serverStartDate, num_of_reads, num_of_bytes_read, io_stall_read_ms, num_of_writes, num_of_bytes_written,
			io_stall_write_ms, io_stall, size_on_disk_bytes)

		select @nUkeyServer, @cServerName, a.databaseName, b.fileName, a.file_id,
			a.sample_ms, @dServerStartDate,
			a.num_of_reads, a.num_of_bytes_read, a.io_stall_read_ms, a.num_of_writes, a.num_of_bytes_written,
			a.io_stall_write_ms, a.io_stall, a.size_on_disk_bytes
			from #performanceStats a
			left outer join (
				select distinct dbname, fileID, fileName
					from databaseFileSizeLog (nolock)
					where serverName = @cServerName
						and ymd = @dLastFileData
				) b on a.databaseName = b.dbname
					and a.file_id = b.fileID


		drop table #performanceStats
		drop table #serverStartDate

	end

	--*********************************************************************************************************************
	-- CPU and Disk queues
	--*********************************************************************************************************************

	--if replace(@cVersion, space(1), space(0)) like '%sqlserver2005%'
	--	or replace(@cVersion, space(1), space(0)) like '%sqlserver2008%'
	--	or replace(@cVersion, space(1), space(0)) like '%sqlserver2012%'
	--	or replace(@cVersion, space(1), space(0)) like '%sqlserver2014%'
	--begin
		create table #cpuTasks (cpuNumber varchar(20), currentTasks int, waitingTasks int)

 		set @cSQLString = '
			create procedure ' + @cProcedureName + '
			as
			begin
				select * from openquery([' + @cServerName + '], ''select scheduler_id as cpuNumber, current_tasks_count as currentTasks, runnable_tasks_count as waitingTasks	from sys.dm_os_schedulers where scheduler_id < 255'')
			end'

		if exists (select * from dbo.sysobjects where [name] = @cProcedurename)
			execute('drop procedure ' + @cProcedureName)

		insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'CPU task queue', @cSQLString, @nUkeyGroup)

		exec sp_executeSQL @cSQLString

		if @bTesting = 1
			print @cSQLString

		insert into #cpuTasks (cpuNumber, currentTasks, waitingTasks)
		EXECUTE(@cProcedureName)

		set @nNumAlerts = (select count(*) from notificationLog (nolock) where serverName = @cServerName and subject like '%tasks waiting%' and ymd >= dateAdd(minute, -10, getDate()))

		begin try
			-- if we regularly see alerts at this time, deprioritize these
			set @nNumOldAlerts = (
				select count(*)
					from v_notificationLog_all
					where serverName = @cServerName
						and subject like '%tasks waiting%'
						and (
							(
								ymd >= dateAdd(minute, -15, dateAdd(day, -1, getDate()))
								and ymd <= dateAdd(minute, 15, dateAdd(day, -1, getDate()))
								)
							or (
								ymd >= dateAdd(minute, -15, dateAdd(week, -1, getDate()))
								and ymd <= dateAdd(minute, 15, dateAdd(week, -1, getDate()))

								)
							)
					)
		end try
		begin catch
			print error_message()
		end catch

		insert into #results (severity, subject, message)
		select
			case
				when @bIsMaintenancePeriod = 1 or @nNumOldAlerts > 0 then 3
				when @nNumAlerts > 0 and waitingTasks > 5 and @bIsOffHours = 0 then 1
				else 2 end,
			'CPU ' + convert(varchar(20), cpuNumber) + ' has ' + convert(varchar(20), waitingTasks) + ' tasks waiting.',
			'Time: ' + convert(varchar(20), getDate(), 120) + ' <br>' +
				'CPU ' + convert(varchar(20), cpuNumber) + ' has ' + convert(varchar(20), currentTasks) + ' tasks running and ' + convert(varchar(20), waitingTasks) + ' tasks waiting.'
			from #cpuTasks
			where waitingTasks > (select top 1 cpuQueueThreshold from dm_servers where ukey = @nUkeyServer)

		drop table #cpuTasks

		--***************************************************************************************************
		-- Disk IO Waiting to complete

		create table #waitingIO (ukey int identity, databaseName varchar(500), fileID int, numRequests int, msWaiting bigint)

 		set @cSQLString = '
			create procedure ' + @cProcedureName + '
			as
			begin
				select * from openquery([' + @cServerName + '], ''
		select
			a.[name] as databaseName,
			b.file_id as fileID,
			count(*) as numRequests,
			sum(io_pending_ms_ticks) as msWaiting
			from master..sysdatabases a (nolock)
			join (
				select
					database_id, file_id, io_stall, io_pending_ms_ticks, scheduler_address
					from sys.dm_io_virtual_file_stats(NULL, NULL) t1
					join sys.dm_io_pending_io_requests as t2 on t1.file_handle = t2.io_handle
				) b on a.dbid = b.database_id
			group by a.[name], b.file_id
			order by a.[name], b.file_id
				'')
			end'

		if exists (select * from dbo.sysobjects where [name] = @cProcedurename)
			execute('drop procedure ' + @cProcedureName)

		insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'Disk IO queue', @cSQLString, @nUkeyGroup)

		exec sp_executeSQL @cSQLString

		if @bTesting = 1
			print @cSQLString

		insert into #waitingIO (databaseName, fileID, numRequests, msWaiting)
		EXECUTE(@cProcedureName)

		set @nNumAlerts = (select count(*) from notificationLog (nolock) where serverName = @cServerName and subject like '%requests waiting%' and ymd >= dateAdd(minute, -15, getDate()))

		begin try
			-- if we regularly see alerts at this time, deprioritize these
			set @nNumOldAlerts = (
				select count(*)
					from v_notificationLog_all
					where serverName = @cServerName
						and subject like '%requests waiting%'
						and (
							(
								ymd >= dateAdd(minute, -15, dateAdd(day, -1, getDate()))
								and ymd <= dateAdd(minute, 15, dateAdd(day, -1, getDate()))
								)
							or (
								ymd >= dateAdd(minute, -15, dateAdd(week, -1, getDate()))
								and ymd <= dateAdd(minute, 15, dateAdd(week, -1, getDate()))

								)
							)
					)
		end try
		begin catch
			print error_message()
		end catch

		insert into #results (severity, subject, message)
		select
			-- weight based on how long and whether this is the first alert in the last 10 minutes
			case
				-- if this is a period of maintenance (for PRO or otherwise) then we do not care at all
				when @bIsMaintenancePeriod = 1 then 3

				-- production server with excessive disk queueing (and for a long time) is SEV1
				when @bIsProduction = 1 and msWaiting > 25000 and @nNumOldAlerts > 0 and @nNumAlerts > 5 then 2

				---- production server otherwise is SEV2
				--when @bIsProduction = 1 then 2

				---- this will catch non-production servers with excessive disk queueing (and for a long time) and make them SEV2 (but only during business hours)
				--when msWaiting > 25000 and @nNumOldAlerts > 0 and @nNumAlerts > 5 and @bIsOffHours = 0 then 2

				-- otherwise there is only a little waiting on a non-production server and we don't care
				else 3

				end as severity,
			convert(varchar(20), isnull(a.numRequests, 0)) + ' requests ' +
				'waiting for ' + convert(varchar(20), a.msWaiting) + 'ms on "' + isnull(left(b.filePath, 3), 'N/A') + '"' as subject,
			'Time: ' + convert(varchar(20), getDate(), 120) + '<br>' +
				'Database ' + isnull(a.databaseName, 'N/A') + ' ' +
				'has ' + convert(varchar(20), isnull(a.numRequests, 0)) + ' requests ' +
				'waiting for ' + convert(varchar(20), a.msWaiting) + 'ms on "' + isnull(left(b.filePath, 3), 'N/A') + '"' as message
			from #waitingIO a
			left outer join (
				select
					distinct dbName as databaseName, fileID, fileName as filePath
					from databaseFileSizeLog (nolock)
					where serverName = @cServerName
						and ymd >= dateAdd(hour, -24, getDate())
				) b on a.databaseName = b.databaseName
					and a.fileID = b.fileID
			where a.msWaiting >= (select top 1 diskQueueMSThreshold from dm_servers where ukey = @nUkeyServer) -- or a.numRequests >= 2
				-- sanity check
				and a.msWaiting < 1000*60*5

		drop table #waitingIO
	--end

	--*********************************************************************************************************************
	-- Send output to the notification system
	--*********************************************************************************************************************

	insert into notificationLog_history (runGUID, serverName, stepName, stepData, ukey_group) values (@cRunGUID, @cServerName, 'Calculating results', '', @nUkeyGroup)

	-- automatically deprioritize all issues from test boxen
	insert into notificationLog_stage (ymd, message, severity, subject,
		isJobFailure, isLogShippingJobFailure, isLongRunningJob, isBlocking, isLongRunningProcess,
		isDriveSpace, isLogSize, isEventLog,
		serverName)
	select isnull(ymd, getDate()), message,
		case
			-- silence all severity 1 blocking alerts during our maintenance window
			when @cFriendlyName = 'web08' and datename(weekday, GETDATE()) = 'Sunday' and DATEPART(hour, getDate()) between 2 and 6 and ISNULL(severity, 3) = 1 and isBlocking = 1 then 2
			when @bIsOffHours = 1 and @nOffHoursPriority <> 1 and isnull(severity, 3) = 1 then 2
			else severity
			end,
		subject,
		isJobFailure, isLogShippingJobFailure, isLongRunningJob, isBlocking, isLongRunningProcess,
		isDriveSpace, isLogSize, isEventLog,
		case when isnull(isDriveSpace, 0) = 1 then @cServerNamePart else @cFriendlyName end
		from #results

	drop table #results
	drop table #junkString
	drop table #runningJobs
	drop table #locks
	drop table #lockSummary
	drop table #processes
	drop table #buffer
	drop table #lockresults
	DROP TABLE #drives
	drop table #databaseNames
	drop table #fileSizes
	drop table #linkedServers
	drop table #userActivity
	drop table #orphanedUsers
	drop table #lockedObjects
	drop table #jobHistory
	drop table #jobStepHistory
	drop table #maintenancePlanFailures

	if exists (select * from dbo.sysobjects where [name] = @cProcedurename)
		execute('drop procedure ' + @cProcedureName)

	insert into notificationLog_history (runGUID, serverName, stepName, ukey_group) values (@cRunGUID, @cServerName, 'END', @nUkeyGroup)
end
GO
IF OBJECT_ID(N'dbo.pr_monitorBigBrother') IS NOT NULL DROP PROCEDURE [dbo].[pr_monitorBigBrother]
GO
/****** Object:  StoredProcedure [dbo].[pr_monitorBigBrother]    Script Date: 11/6/2026 9:52:52 AM ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
-- update dm_servers set serviceCheck = 1 where isSQLBox = 1 and detailedCheck = 1

-- select top 100 * from messagesSent order by ymd desc
-- select top 100 * from notificationLog order by ymd desc
-- select * from notificationLog_stage

CREATE procedure [dbo].[pr_monitorBigBrother]
as
begin
	set nocount on

	declare @nMinutesBackToLook int
	declare @cSQLString nvarchar(4000)
	declare @cVersion varchar(500)
	declare @cThisJob varchar(200)
	declare @cServerName varchar(100)
	declare @cThisServerName varchar(100)
	declare @cBuffer varchar(8000)
	declare @cMACAddress varchar(100)
	declare @cProcedureName varchar(100)
	declare @nSPID int
	declare @dStartTime dateTime
	declare @bMonitorProcesses bit
	declare @nUkey int
	declare @nUkeyServer int
	declare @nThisUkey int
	declare @nUkeyGroup int

	declare @cThisSubject varchar(8000)
	declare @cThisMessage varchar(8000)
	declare @cJobName varchar(1000)

	declare @nNumSuccess int
	declare @nNumFailure int
	declare @bSuccess bit
	declare @nUkeyJob int

	declare @dLastSuccess dateTime
	declare @dLastFailure dateTime
	declare @dEndTime dateTime
	declare @dLastCheck dateTime

	set @nUkeyServer = -1

	-- if we need to watch this server, flip this bit on
	if exists (select top 1 settingValue from dm_settings (nolock) where settingName = 'Watch SQLBeat running processes' and settingValue = '1')
		set @bMonitorProcesses = 1
	else
		set @bMonitorProcesses = 0

	-- insert into hist_monitorBigBrother (stepName) values ('Starting')

	set @cThisServerName = convert(varchar(100), serverProperty('servername'))

	set @cServerName = 'LOCAL'

	set @nMinutesBackToLook = 30
	set @cVersion = (select @@version)

	-- We need to know if it's business hours so we can queue the low priority alerts
	declare @bIsOffHours bit

	if (select dbo.fn_isBusinessHours()) = 1
		set @bIsOffHours = 0
	else
		set @bIsOffHours = 1

	set @cProcedureName = 'pr_notificationTemp_me'

	--*********************************************************************************************************************
	-- Tables
	--*********************************************************************************************************************


	create table #jobHistory (ukey int identity, job_id varchar(100), jobName varchar(1000), jobOutcome varchar(8000), runningSeconds int, ymd dateTime, isSuccess bit, isEnabled bit)
	create table #jobStepHistory (ukey int identity, job_id varchar(100), jobName varchar(1000), stepName varchar(1000), stepOutcome varchar(8000), runningSeconds int, ymd dateTime, isSuccess bit, ymd_jobRun dateTime, stepCommand varchar(8000), stepNumber int)

	create table #runningJobs (Job_ID varchar(100), Last_Run_Date int, Last_Run_Time varchar(6), Next_Run_Date int, Next_Run_Time varchar(6),
		Next_Run_Schedule_ID int, Requested_To_Run int, Request_Source int, Request_Source_ID varchar(100), Running int,
		Current_Step int, Current_Retry_Attempt int, State int, ymd dateTime, last_run_outcome int, job_id_char varchar(100),
		nextRun dateTime, minutesRunning decimal(20,2), secondsRunning int, startTime dateTime, jobName varchar(200), spidStartTime dateTime,
		currentStepName varchar(200), currentStepText varchar(1000),
		expectedRunningSeconds int default 0, maxRunningSeconds int default 0, isSystemJob bit default 0, spid int)

	create table #runningJobs_temp (Job_ID uniqueIdentifier, Last_Run_Date int, Last_Run_Time varchar(6), Next_Run_Date int, Next_Run_Time varchar(6),
			Next_Run_Schedule_ID int, Requested_To_Run int, Request_Source int, Request_Source_ID varchar(100), Running int,
			Current_Step int, Current_Retry_Attempt int, State int)

	create table #results (ukey int identity, subject varchar(300), message varchar(8000), severity int default 3,
			isJobFailure bit default 0, isLogShippingJobFailure bit default 0, isLongRunningJob bit default 0,
			isBlocking bit default 0, isLongRunningProcess bit default 0, isDriveSpace bit default 0,
			isLogSize bit default 0, isEventLog bit default 0, serverName varchar(100) default @@serverName,
			ymd dateTime default getDate())

	create table #processes (spid int, status varchar(100), login varchar(100), hostname varchar(128),
		blockedBy varchar(20), dbName varchar(128), command varchar(100), cputime int, diskio int,
		lastBatch varchar(100), programName varchar(100), buffercontents varchar(3000),
		lastBatchTime dateTime, locks varchar(4000),
		isBlocked bit default 0, isBlocker bit default 0, isWild bit default 0,
		sql_handle binary(20), ignoreSPID bit default 0,
		lastWaitType varchar(32), login_time dateTime, net_address varchar(12),
		waitType binary(2), waitTime bigint, waitResource varchar(256), ymd dateTime default getDate())

	create table #userActivity (spid int, macAddress varchar(50), bufferContents varchar(3000), nastyLine varchar(3000), ukey int identity)

	create table #locks (spid int, dbid int, objid int, indid int, type varchar(8000), resource varchar(8000), mode varchar(8000), status varchar(8000))

	create table #lockSummary (dbid int, objid int, type varchar(20), mode varchar(10), locks int)

	create table #lockresults (tablename varchar(200))

	create table #junkString (results varchar(500))

	-- insert into hist_monitorBigBrother (stepName) values ('Tables Created')


	if @bMonitorProcesses = 1
	begin
		--*********************************************************************************************************************
		-- Blocked processes
		--*********************************************************************************************************************

		set @cSQLString = '
			SELECT a.spid, a.status, convert(sysname, rtrim(a.loginame)) as login, a.hostname,
					case when a.blocked = 0 Then space(0) else convert(varchar(5), a.blocked) end as blkBy,
					b.[name] as DBName, a.cmd as command, a.cpu as cputime, a.physical_io as diskio,
					substring( convert(varchar,a.last_batch,111) ,6  ,5 ) + space(1) + substring( convert(varchar,a.last_batch,113) ,13 ,8 ) as LastBatch,
					a.program_name, a.lastWaitType, a.login_time, a.net_address, a.last_batch, a.waitType, a.waitTime, a.waitResource,
					getDate() as ymd
					from master.dbo.sysprocesses a
					left outer join master.dbo.sysdatabases b on a.dbid = b.dbid
					where a.spid > 50'

		insert into #processes (spid, status, login, hostname, blockedby, dbname, command, cputime, diskio,
			lastbatch, programName, lastWaitType, login_time, net_address, lastBatchTime, waitType, waitTime,
			waitResource, ymd)
		exec sp_executeSQL @cSQLString

		-- insert into hist_monitorBigBrother (stepName) values ('Processes returned')

		update #processes
			set blockedBy = rtrim(ltrim(replace(blockedBy, '.', '')))

		-- get rid of any system processes that we don't so much care about
		update #processes
			set ignoreSPID = 1
			where rtrim(command) in ('LOG WRITER', 'CHECKPOINT SLEEP', 'TASK MANAGER',
					'AWAITING COMMAND', 'GHOST CLEANUP', 'DBCC', 'BACKUP', 'SIGNAL HANDLER', 'LOCK MONITOR')
				or rtrim(ltrim(hostName)) = '.'
				or rtrim(ltrim(hostname)) = @@servername

		-- blocked
		update #processes
			set isBlocked = 1
			from #processes a
			join (
				select a.spid
					from #processes a
					left outer join #processes b on a.blockedBy = b.spid
					where a.blockedBy <> ''
						-- we don't care if both SPIDs are restoring logs because there isn't really much we can do about it
						and isnull(a.command, '') not like '%RESTORE LOG%'
						and isnull(b.command, '') not like '%RESTORE LOG%'
						and a.spid <> b.spid

						and not (isnull(b.login, '') = '' and isnull(rtrim(b.command), '') = '')
				) b on a.spid = b.spid

		update #processes
			set isBlocker = 1
			where spid in (select distinct blockedBy from #processes where blockedBy <> '')

		-- wild
		update #processes
			set isWild = 1
			from #processes
			where (cputime > 400000 or diskio > 125000)

				and programName <> 'SQLAgent - Alert Engine'			and rtrim(command) not in ('LOG WRITER', 'CHECKPOINT SLEEP', 'TASK MANAGER',
					'GHOST CLEANUP', 'DBCC', 'RESTORE LOG', 'KILLED/ROLLBACK')
				and rtrim(command) not like '%backup%'
				and rtrim(command) not like '%restore%'
				-- this is a job, and we'll catch it elsewhere
				and programName not like '%SQLAGENT%'
				and (
					abs(dateDiff(minute, lastBatchTime, getDate())) >= 5 --between 5 and @nMinutesBackToLook*3
					or datePart(year, lastbatchTime) = 1900
					)

		update #processes
			set hostname = b.hostname,
				login = b.login
			from #processes a
			join (
				select spid, max(hostname) as hostname, max(login) as login
					from #processes
					group by spid
				) b on a.spid = b.spid
			where isnull(a.hostname, '') = ''
				or isnull(a.login, '') = ''

		-- insert into hist_monitorBigBrother (stepName) values ('Processes flagged')

		--*********************************************************************************************************************
		-- begin INPUTBUFFER: for each SPID, figure out what the last command they sent over is

		declare @cSharedFolder varchar(500)
		set @cSharedFolder = (select top 1 settingValue from notification.dbo.dm_settings where settingName = 'Shared Folder')

		-- without password, for local boxes that'll accept sqladmin under windows authentication
		set @cSQLString = 'osql -S' + @cServerName + ' -E -n -h-1 -w300 -dmaster -i"' + @cSharedFolder + '\all_user_activity.SQL"'

		insert into #userActivity (nastyLine)
		exec master..xp_cmdShell @cSQLString

		update #userActivity set nastyLine = rtrim(ltrim(replace(replace(replace(nastyLine, char(9), ''), char(13), ''), '  ', ' ')))

		delete from #userActivity where nastyLine = ''or nastyLine = 'null'

		update #userActivity
			set spid = dbo.fn_returnListItem(nastyLine, 1, '||'),
				macAddress = dbo.fn_returnListItem(nastyLine, 2, '||'),
				bufferContents = dbo.fn_returnListItem(nastyLine, 3, '||')
			where left(nastyLine, 2) = '||'

		update #userActivity
			set bufferContents = nastyLine
			where spid is null

		update #userActivity
			set nastyLine = null

		set @cBuffer = ''

		update #userActivity
			set @cBuffer = bufferContents = left(case when spid is null then @cBuffer else '' end + isnull(bufferContents, '') + char(13), 3000),
				@cMacAddress = macAddress = case when macAddress is null then @cMacAddress else macAddress end,
				@nSPID = spid = case when spid is null then @nSPID else spid end

		update #processes
			set buffercontents = left(b.bufferContents, 3000)
			from #processes a
			join (
				select a.spid, a.macAddress, a.bufferContents
					from #userActivity a
					join (
						select spid, macAddress, max(ukey) as ukey
							from #userActivity
							group by spid, macAddress
						) b on a.spid = b.spid
							and a.macAddress = b.macAddress
							and a.ukey = b.ukey
				) b on a.spid = b.spid
				and a.net_address = b.macAddress

		-- if the SPID's last command includes a single quote, incorporating it into the string causes all sorts of problems
		update #processes
			set command = replace(command, '''', '"'),
				buffercontents = replace(replace(replace(replace(buffercontents, '''', '"'), '**', '*'), '**', '*'), '**', '*'),
				hostname = rtrim(ltrim(replace(hostname, '  ', ' ')))

		-- end INPUTBUFFER
		--*********************************************************************************************************************

		-- insert into hist_monitorBigBrother (stepName) values ('SPID buffers returned')

		--*********************************************************************************************************************
		-- BEGIN locks held by SPIDs which are blocked or are blocking
		set @nSPID = 0

		declare @nDBID int
		declare @nObjID int
		declare @nLocks int
		declare @cMode varchar(10)
		declare @cLockType varchar(20)
		declare @cDatabaseName varchar(100)
		declare @cLocks varchar(4000)
		declare @cTableName varchar(200)

		while exists (
			select top 1 spid
				from #processes
				where (isBlocked = 1 or isBlocker = 1 or isWild = 1)
					and spid > @nSPID
				order by spid
			)
		begin
			truncate table #locks
			truncate table #lockSummary

			select top 1 @nSPID = spid
				from #processes
				where (isBlocked = 1 or isBlocker = 1 or isWild = 1)
					and spid > @nSPID
				order by spid

			insert into #locks
			exec master.dbo.sp_lock @nSPID

			insert into #lockSummary
			select isnull(dbid, 0) as dbid,
				isnull(objid, 0) as objid,
				isnull(type, '') as type,
				isnull(mode, '') as mode,
				count(*) as locks
				from #locks
				where objid <> 0
					and dbID not in (select dbID from master.dbo.sysdatabases where [name] in ('master', 'model', 'msdb'))
				group by dbid, objid, type, mode

			insert into #lockSummary
			select isnull(rsc_dbid, 0) as rsc_dbid,
				isnull(rsc_objid, 0) as rsc_objid,
				case when isnull(req_status, 0) = 1 then 'Granted'
					when isnull(req_status, 0) = 2 then 'Converting'
					when isnull(req_status, 0) = 3 then 'Waiting'
					else 'Unknown'
					end as type,
				'' as mode,
				count(*)
				from master.dbo.syslockinfo
				where req_spid = @nSPID
					and rsc_objid <> 0
				group by rsc_dbid, rsc_objid,
					case when isnull(req_status, 0) = 1 then 'Granted'
						when isnull(req_status, 0) = 2 then 'Converting'
						when isnull(req_status, 0) = 3 then 'Waiting'
						else 'Unknown'
						end

			set @cLocks = ''

			while exists (select top 1 * from #lockSummary)
			begin
				select top 1 @nDBID = dbid, @nObjID = objid, @cLockType = type, @nLocks = locks, @cMode = mode from #lockSummary

				if @nObjID is null or @nDBID is null
				begin
					delete from #lockSummary where isnull(dbid, 0) = isnull(@nDBID, 0) and isnull(objid, 0) = isnull(@nObjID, 0) and type = @cLockType
					continue
				end

				set @cDatabaseName = (
					select top 1 [name ]
						from master.dbo.sysdatabases
						where dbid = @nDBID
							and (status & 32) <> 32 -- loading
							and (status & 64) <> 64 -- prerecovery
							and (status & 128) <> 128 -- recovery
							and (status & 512) <> 512 -- offline
							and (status & 4096) <> 4096 -- single user
					)

				if @cDatabaseName is null
				begin
					delete from #lockSummary where isnull(dbid, 0) = isnull(@nDBID, 0) and isnull(objid, 0) = isnull(@nObjID, 0) and type = @cLockType
					continue
				end

				set @cSQLString = '
					create procedure ' + @cProcedureName + '
					as
					begin
						insert into #lockresults
						select name
							from [' + @cDatabaseName + '].dbo.sysobjects
							where id = ' + convert(varchar(20), @nObjID) + '
					end'

				if exists (select * from dbo.sysobjects where [name] = @cProcedurename)
					execute('drop procedure ' + @cProcedureName)

				exec sp_executeSQL @cSQLString

				begin try
					EXECUTE(@cProcedureName)
				end try
				begin catch
					if error_message() like '%in the middle of a restore%'
					begin
						delete from #lockSummary where isnull(dbid, 0) = isnull(@nDBID, 0) and isnull(objid, 0) = isnull(@nObjID, 0) and type = @cLockType
						continue
					end
				end catch

				set @cTableName = (select top 1 tableName from #lockResults)
				truncate table #lockResults

				set @cLocks = left(@cLocks + isnull(rtrim(ltrim(@cDatabaseName)), '') + '.' +
					isnull(rtrim(ltrim(@cTableName)), '') + ': ' +
					isnull(@cLocktype, '') + ', ' +
					isnull(@cMode, '') +
					isnull('(' + convert(varchar(20), @nLocks) + ')', '') +
					char(13), 4000)

				while charindex('__', @cLocks) > 0
					set @cLocks = replace(@cLocks, '__', '_')

				delete from #lockSummary where dbid = @nDBID and objid = @nObjID and type = @cLockType
			end

			update #processes
				set locks = @cLocks
				where spid = @nSPID

		end


		-- END locks held by blockers or blocked
		--*********************************************************************************************************************

		-- insert into hist_monitorBigBrother (stepName) values ('Lock status updated')

		insert into processLog(serverName, spid, status, login, hostname, blockedBy, dbName, command, cputime, diskio,
			lastbatch, programName,	buffercontents, lastBatchTime, locks, isBlocked, isBlocker, isWild, sql_handle,
			lastWaitType, login_time, net_address, waitType, waitTime, waitResource, ymd)
		select @@serverName, spid, status, login, hostname, blockedBy, dbName, command, cputime, diskio,
			lastbatch, programName,	buffercontents, lastBatchTime, locks, isBlocked, isBlocker, isWild, sql_handle,
			lastWaitType, login_time, net_address, waitType, waitTime, waitResource, ymd

			from #processes

		-- insert into hist_monitorBigBrother (stepName) values ('Records inserted into processLog')
	end

	-- The 2010 Scheduler database kept its own job tables (scheduler.dbo.jobs). SQL Free Agent, which has
	-- replaced it, keeps jobs in msdb like SQL Server Agent, so it takes the msdb branch below.
	if object_id('scheduler.dbo.jobs') is not null
	begin
		--print 'Here we use the 2010 Scheduler database'

		-- drop table #jobStarting
		select
			ukey_job,
			a.ymd,
			ukey as ukey_start,
			convert(int, 0) as ukey_stop,
			convert(int, 0) as ukey_nextStart,
			convert(bit, 0) as jobCompleted
			into #jobStarting
			from scheduler.dbo.jobHistory a (nolock)
			where ukey_jobStep = 0
				and stepOutput = 'Starting'
				and a.ymd >= dateAdd(hour, -2, getDate())

		update #jobStarting
			set ukey_nextStart = b.ukey_nextStart
			from #jobStarting a
			join (
				select a.ukey_start, min(b.ukey_start) as ukey_nextStart
					from #jobStarting a
					join #jobStarting b on a.ukey_job = b.ukey_job
						and b.ukey_start > a.ukey_start
					group by a.ukey_start
				) b on a.ukey_start = b.ukey_start

		update #jobStarting
			set ukey_stop = b.ukey_stop,
				jobCompleted = 1
			from #jobStarting a
			join (
				select a.ukey_job, a.ukey_start, min(b.ukey) as ukey_stop
					from #jobStarting a
					join scheduler.dbo.jobHistory b (nolock) on a.ukey_job = b.ukey_job
						and b.ukey > a.ukey_start
						and b.ymd < dateAdd(hour, 6, a.ymd)
						and b.stepOutput = 'Done'
						and (
							b.ukey < a.ukey_nextStart
							or isnull(a.ukey_nextStart, 0) = 0
							)
					group by a.ukey_job, a.ukey_start
				) b on a.ukey_start = b.ukey_start
					and a.ukey_job = b.ukey_job

		update #jobStarting
			set ukey_stop = ukey_nextStart,
				jobCompleted = 1
			where isnull(ukey_stop, 0) = 0
				and isnull(ukey_nextStart, 0) <> 0

		-- select * from #jobStarting where jobCompleted = 0

		insert into #jobHistory (job_id, jobName, jobOutcome, runningSeconds, ymd, isSuccess, isEnabled)
		select
			convert(varchar(20), a.ukey),
			a.jobName,
			case when c.ukey is null then 'Failure' else 'Success' end as jobOutcome,
			convert(decimal(10,2), convert(decimal(10,2), c.runtime) / 1000.00),
			b.ymd,
			case when c.ukey is null then 0 else 1 end as isSuccess,
			a.isEnabled
			from scheduler.dbo.jobs a (nolock)
			join #jobStarting b on a.ukey = b.ukey_job
				and b.jobCompleted = 1
			left outer join scheduler.dbo.jobHistory c (nolock) on a.ukey = c.ukey_job
				and c.ukey_jobStep = 0
				and c.stepOutput = 'Done'
				and c.ukey >= b.ukey_start
				and c.ukey <= b.ukey_stop

		insert into #jobStepHistory (job_id, jobName, stepName, stepOutcome, runningSeconds, ymd, isSuccess, stepCommand, stepNumber)
		select
			convert(varchar(20), a.ukey) as job_id,
			a.jobName,
			left(d.stepName, 1000),
			left(c.stepOutput, 8000) as jobOutcome,
			convert(decimal(20,2), convert(decimal(20,2), c.runtime) / 1000.00),
			c.ymd,
			case when c.isError = 0 then 1 else 0 end as isSuccess,
			left(d.stepText, 8000),
			d.stepNumber
			from scheduler.dbo.jobs a (nolock)
			join #jobStarting b on a.ukey = b.ukey_job
				and b.jobCompleted = 1
			join scheduler.dbo.jobHistory c (nolock) on a.ukey = c.ukey_job
				and c.ukey_jobStep <> 0
				and c.ukey >= b.ukey_start
				and c.ukey <= b.ukey_stop
			join scheduler.dbo.jobSteps d (nolock) on a.ukey = d.ukey_job
				and c.ukey_jobStep = d.ukey

		insert into #runningJobs (job_id, secondsRunning, jobName, startTime, minutesRunning)
		select
			convert(varchar(20), a.ukey) as job_id,
			datediff(second, nextRun, getDate()) as secondsRunning,
			left(a.jobName, 200),
			a.nextRun as startTime,
			convert(decimal(20,2), convert(decimal(20,2), datediff(second, nextRun, getDate())) / 60.00) as minutesRunning
			from scheduler.dbo.jobs a (nolock)
			where isnull(currentStatus, '') = 'Running'

		update #runningJobs
			set currentStepName = left(d.stepName, 200),
				currentStepText = left(d.stepText, 1000)
			from #runningJobs a
			join (
				select ukey_job, max(ukey) as ukey
					from scheduler.dbo.jobHistory (nolock)
					where ymd >= dateAdd(hour, -6, getDate())
					group by ukey_job
				) b on convert(int, job_id) = b.ukey_job
			join scheduler.dbo.jobHistory c (nolock) on b.ukey_job = c.ukey_job
				and b.ukey = c.ukey
			join scheduler.dbo.jobSteps d (nolock) on c.ukey_jobStep = d.ukey
				and b.ukey_job = d.ukey_job


	end

	else
	begin

		--*********************************************************************************************************************
		-- Job average runtimes
		--*********************************************************************************************************************

		declare @dLastJobData dateTime
		set @dLastJobData = dateAdd(hour, -12, getDate())

		declare @cJobID uniqueIdentifier
		set @cJobID = null

	--	declare @cJobName varchar(1000)
		set @cJobName = ''

		create table #jobInstances (job_id uniqueIdentifier, instance_id int)

		while exists (select top 1 job_id from msdb.dbo.sysjobs (nolock) where [name] > @cJobName)
		begin
			select top 1
				@cJobID = job_id,
				@cJobName = [name]
				from msdb.dbo.sysjobs (nolock)
				where [name] > @cJobName
				order by [name]

			insert into #jobInstances (job_id, instance_id)
			select top 50 @cJobId, instance_id
				from msdb.dbo.sysjobhistory (nolock)
				where job_id = @cJobId
				order by instance_id desc
		end

		-- jobs
		insert into #jobHistory (job_id, jobName, jobOutcome, runningSeconds, ymd, isSuccess, isEnabled)
		select
			a.job_id,
			left(a.[name], 1000) as jobName,
			case when message not like '%the job succeeded%' then left(b.message, 8000) else '' end as jobOutcome,

			right(convert(varchar(10), run_duration), 2) +
				left(right('000000' + convert(varchar(10), run_duration), 4), 2) * 60 +
				left(right('000000' + convert(varchar(10), run_duration), 6), 2) * 60 * 60 as runningSeconds,

			left(run_date, 4) + '-' +
				left(right(run_date, 4), 2) + '-' +
				right(run_date, 2) + ' ' +
				left(right('000000' + convert(varchar(20), run_time), 6), 2) + ':' +
				left(right(right('000000' + convert(varchar(20), run_time), 6), 4), 2) + ':' +
				right(right('000000' + convert(varchar(20), run_time), 6), 2) + '.000' as ymd,

			b.run_status as isSuccess,
			a.enabled as isEnabled

			from msdb.dbo.sysjobs a
			join msdb.dbo.sysjobhistory b on a.job_id = b.job_id
				and b.step_id = 0
			join #jobInstances c on a.job_id = c.job_id
				and b.instance_id = c.instance_id
			where left(run_date, 4) + '-' +
				left(right(run_date, 4), 2) + '-' +
				right(run_date, 2) + ' ' +
				left(right('000000' + convert(varchar(20), run_time), 6), 2) + ':' +
				left(right(right('000000' + convert(varchar(20), run_time), 6), 4), 2) + ':' +
				right(right('000000' + convert(varchar(20), run_time), 6), 2) + '.000' >= '' + convert(varchar(20), @dLastJobData, 120) + ''
			order by a.job_id, b.run_date, right('000000' + convert(varchar(20), b.run_time), 6)

		-- steps
		insert into #jobStepHistory (job_id, jobName, stepName, stepOutcome, runningSeconds, ymd, isSuccess, stepCommand, stepNumber)
		select
			a.job_id, left(a.[name], 1000) as jobName, left(b.step_name, 1000) as stepName,
			case when message not like '%the step succeeded%' then left(b.message, 8000) else '' end as stepOutcome,

			right(convert(varchar(10), run_duration), 2) +
				left(right('000000' + convert(varchar(10), run_duration), 4), 2) * 60 +
				left(right('000000' + convert(varchar(10), run_duration), 6), 2) * 60 * 60 as runningSeconds,

			left(run_date, 4) + '-' +
				left(right(run_date, 4), 2) + '-' +
				right(run_date, 2) + ' ' +
				left(right('000000' + convert(varchar(20), run_time), 6), 2) + ':' +
				left(right(right('000000' + convert(varchar(20), run_time), 6), 4), 2) + ':' +
				right(right('000000' + convert(varchar(20), run_time), 6), 2) + '.000' as ymd,

			b.run_status as isSuccess,
			left(c.command, 8000),
			b.step_id

			from msdb.dbo.sysjobs a
			join msdb.dbo.sysjobhistory b on a.job_id = b.job_id
				and b.step_id <> 0
			join msdb.dbo.sysjobsteps c on a.job_id = c.job_id
				and b.step_id = c.step_id
			join #jobInstances d on a.job_id = d.job_id
				and b.instance_id = d.instance_id
			where left(run_date, 4) + '-' +
				left(right(run_date, 4), 2) + '-' +
				right(run_date, 2) + ' ' +
				left(right('000000' + convert(varchar(20), run_time), 6), 2) + ':' +
				left(right(right('000000' + convert(varchar(20), run_time), 6), 4), 2) + ':' +
				right(right('000000' + convert(varchar(20), run_time), 6), 2) + '.000' >= '' + convert(varchar(20), @dLastJobData, 120) + ''
			order by a.job_id, b.run_date, b.run_time, b.step_id

		drop table #jobInstances

		begin try
			-- SQL Server Express has no SQL Server Agent; SQL Free Agent's pr_enumJobs returns the same columns
			if convert(int, serverproperty('EngineEdition')) = 4
				insert into #runningJobs_temp (job_id, last_run_date, last_run_time, next_run_date, next_run_time, next_run_schedule_id, requested_to_run,
					request_source, request_source_id, running, current_step, current_retry_attempt, state)
				exec Scheduler.dbo.pr_enumJobs 1, ''
			else
				insert into #runningJobs_temp (job_id, last_run_date, last_run_time, next_run_date, next_run_time, next_run_schedule_id, requested_to_run,
					request_source, request_source_id, running, current_step, current_retry_attempt, state)
				exec master.dbo.xp_sqlagent_enum_jobs 1, ''
		end try
		begin catch

		end catch

		-- we have to do this double-process to accommodate the uniqueIdentifier job_id field
		insert into #runningJobs (job_id, last_run_date, last_run_time, next_run_date, next_run_time, next_run_schedule_id, requested_to_run,
			request_source, request_source_id, running, current_step, current_retry_attempt, state)
		select convert(varchar(100), job_id), last_run_date, last_run_time, next_run_date, next_run_time, next_run_schedule_id, requested_to_run,
			request_source, request_source_id, running, current_step, current_retry_attempt, state
			from #runningJobs_temp

		update #runningJobs
			set last_run_outcome = b.last_run_outcome
			from #runningJobs a
			join msdb.dbo.sysjobservers b  on convert(varchar(100), a.job_id) = convert(varchar(100), b.job_id)

		update #runningJobs
			set jobName = isnull(left(rtrim(ltrim(convert(varchar(100), b.name))), 200), '')
			from #runningJobs a
			left outer join msdb.dbo.sysjobs b  on convert(varchar(100), a.job_id) = convert(varchar(100), b.job_id)

		update #runningJobs
			set currentStepName = left(b.step_name, 200),
				currentStepText = left(b.command, 1000)
			from #runningJobs a
			join msdb.dbo.sysjobsteps b on convert(varchar(100), a.job_id) = convert(varchar(100), b.job_id)
			where isnull(a.current_step, 0) > 0

		update #runningJobs
			set job_id_char = dbo.fn_hex_to_char(convert(varbinary, job_id),16)

		update #runningJobs
			set Last_Run_Time = replicate('0', 6 - len(rtrim(Last_Run_Time))) + rtrim(ltrim(Last_Run_Time))
			where len(rtrim(Last_Run_Time)) < 6

		update #runningJobs
			set Next_Run_Time = replicate('0', 6 - len(rtrim(Next_Run_Time))) + rtrim(ltrim(Next_Run_Time))
			where len(rtrim(Next_Run_Time)) < 6

		update #runningJobs
			set ymd = convert(dateTime, left(last_run_date, 4) + '-' + left(right(last_run_date, 4), 2) + '-' + right(last_run_date, 2) + ' ' + left(last_run_time, 2) + ':' + left(right(Last_Run_Time, 4), 2) + ':' + right(Last_Run_Time, 2) + '.000')
			where left(convert(varchar(100), last_run_date), 2) = '20'

		update #runningJobs
			set nextRun = convert(dateTime, left(Next_run_date, 4) + '-' + left(right(Next_run_date, 4), 2) + '-' + right(Next_run_date, 2) + ' ' + left(Next_run_time, 2) + ':' + left(right(Next_Run_Time, 4), 2) + ':' + right(Next_Run_Time, 2) + '.000')
			where left(convert(varchar(100), Next_run_date), 2) = '20'

		-- For SP4, the JOBID is no longer in the programName field. Improvise.
		update #runningJobs
			set spidStartTime = b.spidStartTime
			from #runningJobs a
			join (
				select a.job_id, min(isnull(c.login_time, isnull(c.last_batch, getDate()))) as spidStartTime
					from #runningJobs a
					left outer join master.dbo.sysprocesses c on c.program_name like '%' + a.job_id_char + '%'
					group by a.job_id
				) b on a.job_id = b.job_id

		update #runningJobs
			set startTime = case
				-- kicked off by hand, we already know we didn't match to a running SPID and are likely an SP4 box
				when request_source = 4
					then getDate()

				-- normal case, fired on schedule
				when isnull(nextRun, getDate()) < getDate() and request_source <> 4 -- run on a schedule
					then nextRun

				-- for SP3 and down, the JOBID is in programname for SP_WHO2
				-- this case will code when jobs are fired programmatically or by hand
				when spidStartTime is not null
					then spidStartTime

				-- ymd=lastruntime
				-- only valid when the job is not running
				when running = 0
					then ymd

				else getDate()
				end

		update #runningJobs
			set startTime = null
			where startTime is not null
				and dateDiff(hour, startTime, getDate()) > 12

		update #runningJobs
			set minutesRunning = convert(decimal(10,2), isnull(dateDiff(second, startTime, getDate()), 0)) / 60.00,
				secondsRunning = isnull(dateDiff(second, startTime, getDate()), 0)

		update #runningJobs
			set running = 0
			where abs(dateDiff(minute, startTime, getDate())) < 5
				or abs(dateDiff(minute, nextRun, getDate())) < 5

		update #runningJobs
			set spid = c.spid
			from #runningJobs a
			left outer join master..sysprocesses c (nolock) on substring(c.program_name,32,32)= a.job_id_char

	end

	--*********************************************************************************************************************
	-- Add job data to local mart tables
	--*********************************************************************************************************************

	insert into dm_serverJobs (ukey_server, jobName, job_id, isEnabled)
	select distinct @nUkeyServer, a.jobName, a.job_id, a.isEnabled
		from #jobHistory a
		left outer join dm_serverJobs b (nolock) on b.ukey_server = @nUkeyServer
			and b.jobName = a.jobName
			and convert(varchar(100), a.job_id) = convert(varchar(100), b.job_id)
		where b.ukey is null

	insert into dm_serverJobSteps (ukey_server, ukey_job, stepName, stepCommand, stepNumber)
	select distinct @nUkeyServer, a.ukey, b.stepName, b.stepCommand, b.stepNumber
		from dm_serverJobs a
		join #jobStepHistory b on convert(varchar(100), a.job_id) = convert(varchar(100), b.job_id)
		left outer join dm_serverJobSteps c (nolock) on c.ukey_server = @nUkeyServer
			and a.ukey = c.ukey_job
			and b.stepNumber = c.stepNumber
		where a.ukey_server = @nUkeyServer
			and c.ukey is null

	update dm_serverJobSteps
		set stepCommand = b.stepCommand,
			stepName = b.stepName
		from dm_serverJobSteps a
		join (
			select distinct b.ukey as ukey_job, a.stepNumber, a.stepName, a.stepCommand
				from #jobStepHistory a
				join dm_serverJobs b (nolock) on convert(varchar(100), a.job_id) = convert(varchar(100), b.job_id)
					and b.ukey_server = @nUkeyServer
			) b on a.ukey_job = b.ukey_job
				and a.stepNumber = b.stepNumber

	insert into jobHistory (ymd, ukey_job, ukey_server, jobOutcome, runningSeconds, isSuccess)
	select distinct a.ymd, b.ukey, @nUkeyServer, a.jobOutcome, a.runningSeconds, a.isSuccess
		from #jobHistory a
		join dm_serverJobs b (nolock) on convert(varchar(100), a.job_id) = convert(varchar(100), b.job_id)
			and a.jobName = b.jobName
			and b.ukey_server = @nUkeyServer
		left outer join jobHistory c (nolock) on b.ukey = c.ukey_job
			and c.ukey_server = @nUkeyServer
			and a.ymd = c.ymd
		where c.ukey is null

	update #jobStepHistory
		set ymd_jobRun = b.ymd
		from #jobStepHistory a
		join (
			select a.ukey, max(b.ymd) as ymd
				from #jobStepHistory a
				join #jobHistory b on convert(varchar(100), a.job_id) = convert(varchar(100), b.job_id)
					and b.ymd <= a.ymd
				group by a.ukey
			) b on a.ukey = b.ukey

	insert into jobStepHistory (ymd, ukey_job, ukey_server, ukey_jobHistory, ukey_jobStep, stepOutcome, isSuccess, runningSeconds)
	select a.ymd, c.ukey, @nUkeyServer, e.ukey, d.ukey, a.stepOutcome, a.isSuccess, a.runningSeconds
		from #jobStepHistory a
		join #jobHistory b on convert(varchar(100), a.job_id) = convert(varchar(100), b.job_id)
			and a.ymd_jobRun = b.ymd
		join dm_serverJobs c (nolock) on c.ukey_server = @nUkeyServer
			and convert(varchar(100), a.job_id) = convert(varchar(100), c.job_id)
			and b.jobName = c.jobName
		join dm_serverJobSteps d (nolock) on d.ukey_server = @nUkeyServer
			and d.ukey_job = c.ukey
			and d.stepName = a.stepName
		join jobHistory e (nolock) on b.ymd = e.ymd
			and e.ukey_server = @nUkeyServer
			and e.ukey_job = c.ukey
		left outer join jobStepHistory f (nolock) on a.ymd = f.ymd
			and f.ukey_server = @nUkeyServer
			and f.ukey_job = c.ukey
			and f.ukey_jobHistory = e.ukey
			and f.ukey_jobStep = d.ukey
		where f.ukey is null


	--********************************************************************************************************
	--********************************************************************************************************
	-- Now, figure out what is running and what the expected runtime is


	-- now, let's get rid of anything that is not currently running
	delete from #runningJobs where running = 0

	--********************************************************************************************************
	--********************************************************************************************************
	-- Now, let's find any jobs that are running now and running longer than they should

	-- first, look at last weeks at exactly this time
	update #runningJobs
		set expectedRunningSeconds = b.expectedRunningSeconds,
			maxRunningSeconds = b.maxRunningSeconds
		from #runningJobs a
		join (
			select b.job_id,
				avg(runningSeconds) as expectedRunningSeconds,
				max(runningSeconds) as maxRunningSeconds
				from jobHistory a (nolock)
				join dm_serverJobs b (nolock) on a.ukey_job = b.ukey
					and b.ukey_server = @nUkeyServer
				where a.ukey_server = @nUkeyServer
					and (
						a.ymd between dateAdd(week, -1, dateAdd(minute, -30, getDate())) and dateAdd(week, -1, dateAdd(minute, 30, getDate()))
						or a.ymd between dateAdd(week, -2, dateAdd(minute, -30, getDate())) and dateAdd(week, -2, dateAdd(minute, 30, getDate()))
						or a.ymd between dateAdd(week, -3, dateAdd(minute, -30, getDate())) and dateAdd(week, -3, dateAdd(minute, 30, getDate()))
						or a.ymd between dateAdd(week, -4, dateAdd(minute, -30, getDate())) and dateAdd(week, -4, dateAdd(minute, 30, getDate()))
						)
				group by b.job_id
			) b on a.job_id = b.job_id

	-- if that didn't work, look at last few days at this time
	update #runningJobs
		set expectedRunningSeconds = b.expectedRunningSeconds,
			maxRunningSeconds = b.maxRunningSeconds
		from #runningJobs a
		join (
			select b.job_id,
				avg(runningSeconds) as expectedRunningSeconds,
				max(runningSeconds) as maxRunningSeconds
				from jobHistory a (nolock)
				join dm_serverJobs b (nolock) on a.ukey_job = b.ukey
					and b.ukey_server = @nUkeyServer
				where a.ukey_server = @nUkeyServer
					and (
						a.ymd between dateAdd(day, -1, dateAdd(minute, -30, getDate())) and dateAdd(day, -1, dateAdd(minute, 30, getDate()))
						or a.ymd between dateAdd(day, -2, dateAdd(minute, -30, getDate())) and dateAdd(day, -2, dateAdd(minute, 30, getDate()))
						or a.ymd between dateAdd(day, -3, dateAdd(minute, -30, getDate())) and dateAdd(day, -3, dateAdd(minute, 30, getDate()))
						or a.ymd between dateAdd(day, -4, dateAdd(minute, -30, getDate())) and dateAdd(day, -4, dateAdd(minute, 30, getDate()))
						)
				group by b.job_id
			) b on a.job_id = b.job_id
		where isnull(a.expectedRunningSeconds, 0) = 0

	-- and if there's nothing else, look at the last little while
	update #runningJobs
		set expectedRunningSeconds = b.expectedRunningSeconds,
			maxRunningSeconds = b.maxRunningSeconds
		from #runningJobs a
		join (
			select b.job_id,
				avg(runningSeconds) as expectedRunningSeconds,
				max(runningSeconds) as maxRunningSeconds
				from jobHistory a (nolock)
				join dm_serverJobs b (nolock) on a.ukey_job = b.ukey
					and b.ukey_server = @nUkeyServer
				where a.ukey_server = @nUkeyServer
					and a.ymd >= dateAdd(hour, -2, getDate())
				group by b.job_id
			) b on a.job_id = b.job_id
		where isnull(a.expectedRunningSeconds, 0) = 0



	--********************************************************************************************************
	--********************************************************************************************************
	-- We have expected runtime data now, so generate alerts

	-- these we'll handle separately
	update #runningJobs
		set isSystemJob = 1
		where jobName like '%trim history%'
			or jobName like '%eventlog check%'
			or jobName like '%fragmentation check%'
			or jobName like '%configuration check%'
			or jobName like '%detailed check%'
			or jobName like '%maintain report metadata%'
			or jobName like '%integrity check%'
			or jobName like '%import weblogs%'
			or jobName like '%monitor sql objects%'
			or jobName like '%monitor sql statistics%'
			or jobName like '%monitor table sizes%'
			or jobName like '%monitor indexing%'
			or jobName like '%monitor installed%'
			or jobName like '%monitor myself%'
			or jobName like 'maintenance%'
			or jobName like '%mart%'
			or jobName like '%backup%'
			or jobName like '%dashboard - process next server%'
			or jobName like '%production connections%'
			or jobName like '%execution statistics%'

			or jobName like '%LSBackup%'
			or jobName like '%LSRestore%'
			or jobName like '%LSAlert%'

			or jobName like '%monitor files%'
			or jobName like '%website monitor%'

			or jobName like 'MP%'

			or jobName like 'AppDb%'
			or jobName like 'Restore%'
			or jobName like 'Website Monitor%'
			or jobName like 'Weblogs%'

			-- add code to allow certificate renewal to run long
			-- Chris Draper - 02/08/2021 @ 8:47 AM
			or jobName like 'Certificate Renewal%'
			or jobname = 'Send staged messages'

			or jobName = 'CPU Counter Check - All Servers'

	-- jobs that we have a history for
	insert into #results (message, severity, subject, isLongRunningJob)
	select distinct left(
			'Job [' + isnull(rtrim(ltrim(jobName)), '') + '], ' +
			'which usually runs in ' + isnull(convert(varchar(20), expectedRunningSeconds), '') + ' seconds, ' +
			'has been running for ' + convert(varchar(20), secondsRunning) + ' seconds. ' + char(13) + char(13) +
			'Start time: ' + convert(varchar(20), isnull(startTime, '')) + char(13) +
			'Current step: ' + isnull(a.currentStepName, '') + char(13) +
			'Current step text: ' + char(13) + isnull(a.currentStepText, ''), 2000) as message,
		-- if runtime > 2x, then it's a critical alert
		-- otherwise, sit on it
		3 as severity,
		'Job [' + isnull(rtrim(ltrim(jobName)), '') + '] running for ' + convert(varchar(20), convert(int, (minutesRunning/10)) * 10) + ' minutes.' as subject,
		1 as isLongRunningJob
		from #runningJobs a
		where secondsRunning > expectedRunningSeconds * 1.5
			and secondsRunning > 60*10
			-- should be at least 90% of the longest runtime we've observed
			and secondsRunning > maxRunningSeconds * 0.9
			and expectedRunningSeconds > 0
			and isSystemJob = 0

	-- jobs that we do not have a history for
	-- this should be a rare case, only for new jobs
	insert into #results (message, severity, subject, isLongRunningJob)
	select distinct left(
			'Job [' + isnull(rtrim(ltrim(jobName)), '') + '], ' +
			'which has no runtime history, ' +
			'has been running for ' + convert(varchar(20), isnull(secondsRunning, 0)) + ' seconds. ' + char(13) + char(13) +
			'Start time: ' + convert(varchar(20), isnull(startTime, ''), 120) + char(13) +
			'Current step: ' + isnull(a.currentStepName, '')+ char(13) +
			'Current step text: ' + char(13) + isnull(a.currentStepText, ''), 2000) as message,
		-- if runtime > 2x, then it's a critical alert
		-- otherwise, sit on it
		3 as severity,
		'Job [' + isnull(rtrim(ltrim(jobName)), '') + '] running for ' + convert(varchar(20), convert(int, (minutesRunning/10)) * 10) + ' minutes.' as subject,
		1 as isLongRunningJob
		from #runningJobs a
		where secondsRunning > 60*10
			and expectedRunningSeconds = 0
			and isSystemJob = 0

	-- if we found some long running jobs, kill 'em off if they're over five times normal runtime
	if (select count(*) from #results where isLongRunningJob = 1) > 0
	begin
		declare @nThisSPID int

		set @nThisSPID = 50
		set @cThisJob = ''

		while exists (
			select top 1 jobName
				from #runningJobs a
				where jobName > @cThisJob
					and isSystemJob = 0
					and (
						(secondsRunning > 60*15 and expectedRunningSeconds = 0)
						or (
							secondsRunning > expectedRunningSeconds * 5
							and secondsRunning > 60
							-- should be at least 90% of the longest runtime we've observed
--							and secondsRunning > maxRunningSeconds * 0.9
							and expectedRunningSeconds <> 0
						)
					)
			)
		begin

			select top 1 @nThisSPID = spid, @cThisJob = left(jobName, 200)
				from #runningJobs a
				where jobName > @cThisJob
					and isSystemJob = 0
					and (
						(secondsRunning > 60*15 and expectedRunningSeconds = 0)
						or (
							secondsRunning > expectedRunningSeconds * 5
							and secondsRunning > 60
							-- should be at least 90% of the longest runtime we've observed
--							and secondsRunning > maxRunningSeconds * 0.9
							and expectedRunningSeconds <> 0
						)
					)
				order by jobName

			if isnull(@nThisSPID, 0) > 0
			begin
				set @cSQLString = 'kill ' + convert(varchar(20), @nThisSPID)
				exec sp_executeSQL @cSQLString

				insert into #results (message, severity, subject, isLongRunningJob) values (
					'Job [' + @cThisJob + '] running as SPID ' + convert(varchar(20), @nThisSPID) + ' killed at ' + convert(varchar(19), getDate(), 120) + '.',
					3,
					'Job [' + @cThisJob + '] running as SPID ' + convert(varchar(20), @nThisSPID) + ' killed.',
					1)
			end

			if object_id('scheduler.dbo.jobs') is null	-- not the 2010 Scheduler database
			begin
				if convert(int, serverproperty('EngineEdition')) = 4	-- Express: SQL Free Agent
					exec Scheduler.dbo.sp_stop_job @job_name = @cThisJob
				else
					exec msdb..sp_stop_job @job_name = @cThisJob
			end
			else
			begin
				set @nUkeyJob = (select top 1 ukey from scheduler.dbo.jobs where jobName = @cThisJob)

				exec scheduler.dbo.pr_job_stop @nUkeyJob
				exec scheduler.dbo.pr_job_start @nUkeyJob
			end


			insert into #results (message, severity, subject, isLongRunningJob) values (
				'Job [' + @cThisJob + '] sent a STOP command.',
				3,
				'Job [' + @cThisJob + '] sent a STOP command at ' + convert(varchar(19), getDate(), 120) + '.',
				1)
		end
	end

	--********************************************************************************************************
	--********************************************************************************************************
	-- Job Failures

	-- first, identify failures of jobs
	declare @dJobFailure dateTime
	declare @bIsSystemJob bit
	set @nThisUkey = 0

	select a.ukey, a.ukey_job, a.ymd, a.jobOutcome, a.runningSeconds, c.jobName,
		CONVERT(bit, 0) as isSystemJob
		into #failures
		from jobHistory a (nolock)
		join dm_serverJobs c (nolock) on c.ukey_server = @nUkeyServer
			and a.ukey_job = c.ukey
		where a.ukey_server = @nUkeyServer
			and a.isSuccess = 0
			and (
				a.ymd >= dateAdd(minute, -@nMinutesBackToLook, getDate())
				or dateAdd(second, a.runningSeconds, a.ymd) >= dateAdd(minute, -@nMinutesBackToLook, getDate())
				)

	update #failures
		set isSystemJob = 1
		where jobName like '%trim history%'
			or jobName like '%eventlog check%'
			or jobName like '%fragmentation check%'
			or jobName like '%configuration check%'
			or jobName like '%detailed check%'
			or jobName like '%maintain report metadata%'
			or jobName like '%integrity check%'
			or jobName like '%import weblogs%'
			or jobName like '%monitor sql objects%'
			or jobName like '%monitor sql statistics%'
			or jobName like '%monitor table sizes%'
			or jobName like '%monitor indexing%'
			or jobName like '%monitor installed%'
			or jobName like '%monitor myself%'
			or jobName like 'maintenance%'
			or jobName like '%mart%'
			or jobName like '%backup%'
			or jobName like '%production connections%'
			or jobName like '%execution statistics%'

	update #failures
		set jobOutcome = jobOutcome + isnull('<br>' + b.stepOutcome, '')
		from #failures a
		join jobStepHistory b on a.ukey = b.ukey_jobHistory
			and b.ukey_server = @nUkeyServer
			and a.ukey_job = b.ukey_job
			and b.isSuccess = 0

	delete from #failures where jobOutcome like '%in the middle of a restore%'

	while exists (
		select top 1 ukey
			from #failures
			where ukey > @nThisUkey
		)
	begin
		set @cThisSubject = ''

		select top 1
			@nThisUkey = a.ukey,
			@nUkeyJob = a.ukey_job,
			@dJobFailure = a.ymd,
			@bIsSystemJob = isSystemJob,
			@cThisMessage = 'Job ' + a.jobName + ' failed at ' + convert(varchar(20), a.ymd, 120) + '.<br>' +
				'Message: ' + isnull(a.jobOutcome, 'N/A') + '<br>' +
				'Runtime: ' + convert(varchar(20), isnull(runningSeconds, 0)) + 's<br>',
			@cThisSubject = left('Job ' + a.jobName + ' failed at ' + convert(varchar(20), a.ymd, 120) + '.', 300),
			@cJobName = a.jobName
			from #failures a
			where a.ukey > @nThisUkey

		select
			@nNumSuccess = sum(case when a.isSuccess = 1 then 1 else 0 end),
			@nNumFailure = sum(case when a.isSuccess = 0 then 1 else 0 end)
			from jobHistory a (nolock)
			where a.ukey_server = @nUkeyServer
				and a.isSuccess = 0
				and a.ukey_job = @nUkeyJob
				and a.ymd >= dateAdd(minute, -@nMinutesBackToLook, getDate())

		-- if this job has failed more than once in the last 30 minutes, change alert style
		if (@nNumSuccess = 0 and @nNumFailure > 1)
		begin

			set @dLastSuccess = (
				select max(a.ymd)
					from jobHistory a (nolock)
					where a.ukey_server = @nUkeyServer
						and a.ukey_job = @nUkeyJob
						and a.isSuccess = 1
						and a.ymd >= dateAdd(day, -1, getDate())
				)

			set @dLastFailure = (
				select max(a.ymd)
					from jobHistory a (nolock)
					where a.ukey_server = @nUkeyServer
						and a.ukey_job = @nUkeyJob
						and a.isSuccess = 0
						and a.ymd >= dateAdd(day, -1, getDate())
				)

			if @dLastFailure > @dLastSuccess
			begin
				set @cThisSubject = 'Job ' + @cJobName + ' failing at ' + convert(varchar(20), dbo.fn_returnTimeBlock(@dJobFailure), 120)
				set @cThisMessage = 'Job ' + @cJobName + ' is failing. <br>' +
					'Failures: ' + convert(varchar(20), @nNumFailure) + '<br>' +
					'Successes: ' + convert(varchar(20), @nNumSuccess) + '<br>' +
					'Last Failure: ' + convert(varchar(20), @dLastFailure, 120) + '<br>' +
					'Last Success: ' + convert(varchar(20), @dLastSuccess, 120) + '<br>' +
					replicate('=', 20) + '<br>'

				select @cThisMessage = @cThisMessage +
					'==<b>' + isnull(b.stepName, 'N/A') + '</b> @ ' + convert(varchar(20), a.ymd, 120) + ' <br>' +
						'Runtime: ' + convert(varchar(20), isnull(a.runningSeconds, 0)) + 's<br>' +
						'Outcome: ' + case when a.isSuccess = 1 then 'OK' else isnull(a.stepOutcome, 'N/A') end + '<br>' +
						case when a.isSuccess = 1 then '' else 'Step Text:' + isnull(b.stepCommand, 'N/A') end + '<br>'
					from jobStepHistory a (nolock)
					join dm_serverJobSteps b (nolock) on a.ukey_jobStep = b.ukey
						and b.ukey_server = @nUkeyServer
						and b.ukey_job = @nUkeyJob
					where a.ukey_server = @nUkeyServer
						and a.ukey_jobHistory = @nThisUkey
						and a.ukey_job = @nUkeyJob
					order by a.ymd

				if (@cThisMessage like '%eventlog check%' and @cThisMessage like '%timeout expired%')
					or (@cThisMessage like '%configuration check%' and @cThisMessage like '%timeout expired%')
					or (@cThisMessage like '%monitor websites%' and @cThisMessage like '%timeout expired%')
					or @cThisMessage like '%in the middle of a restore%'
				begin
					-- in these cases, we've had a glitch on the SQLBeat side and the server is unavailable.
					continue
				end

				-- don't send a message for this time block
				if dbo.fn_returnTimeBlock(@dJobFailure) < dbo.fn_returnTimeBlock(getDate())
					insert into #results (ymd, subject, message, severity, isJobFailure) values (@dJobFailure, @cThisSubject, @cThisMessage, case when @bIsSystemJob = 1 then 3 else 2 end, 1)

				-- since we've sent out a wrapup email, remove any other mentions of this job
				delete from #failures where ukey_job = @nUkeyJob
			end
		end
		else
		begin

			select @cThisMessage = @cThisMessage +
				'==<b>' + isnull(b.stepName, 'N/A') + '</b> @ ' + convert(varchar(20), a.ymd, 120) + ' <br>' +
					'Runtime: ' + convert(varchar(20), isnull(a.runningSeconds, 0)) + 's<br>' +
					'Outcome: ' + case when a.isSuccess = 1 then 'OK' else isnull(a.stepOutcome, 'N/A') end + '<br>' +
					case when a.isSuccess = 1 then '' else 'Step Text:' + isnull(b.stepCommand, 'N/A') end + '<br>'
				from jobStepHistory a (nolock)
				join dm_serverJobSteps b (nolock) on a.ukey_jobStep = b.ukey
					and b.ukey_server = @nUkeyServer
					and b.ukey_job = @nUkeyJob
				where a.ukey_server = @nUkeyServer
					and a.ukey_jobHistory = @nThisUkey
					and a.ukey_job = @nUkeyJob
				order by a.ymd

			if (@cThisMessage like '%eventlog check%' and @cThisMessage like '%timeout expired%')
				or (@cThisMessage like '%configuration check%' and @cThisMessage like '%timeout expired%')
				or (@cThisMessage like '%monitor websites%' and @cThisMessage like '%timeout expired%')
			begin
				-- in these cases, we've had a glitch on the SQLBeat side and the server is unavailable.
				continue
			end

			-- silence permanently any job failure messages due to a database restore
			if @cThisMessage not like '%in the middle of a restore%' and @cThisMessage not like '%has changed since it was compiled%'
				insert into #results (ymd, subject, message, severity, isJobFailure) values (@dJobFailure, @cThisSubject, @cThisMessage, case when @bIsSystemJob = 1 then 3 else 2 end, 1)
		end
	end

	drop table #failures

	-- then, identify failures of steps where the job succeeded
	set @nThisUkey = 0

	while exists (
		select top 1 ukey
			from jobStepHistory (nolock)
			where ukey_server = @nUkeyServer
				and isSuccess = 0
				and ymd >= dateAdd(minute, -@nMinutesBackToLook, getDate())
				and ukey > @nThisUkey
				and ukey_jobHistory in (
					select distinct ukey
						from jobHistory (nolock)
						where ukey_server = @nUkeyServer
							and isSuccess = 1
							and ymd >= dateAdd(minute, -@nMinutesBackToLook, getDate())
					)
		)
	begin
		set @cThisSubject = ''

		select top 1
			@nThisUkey = a.ukey,
			@nUkeyJob = a.ukey_job,
			@dJobFailure = a.ymd,
			@cThisMessage = 'Job step ' + c.stepName + ' of job ' + b.jobName + ' failed at ' + convert(varchar(20), a.ymd, 120) + '.<br>' +
				'Message: ' + isnull(a.stepOutcome, 'N/A') + '<br>' +
				'Runtime: ' + convert(varchar(20), isnull(a.runningSeconds, 0)) + 's<br>' +
				'Text   : ' + isnull(c.stepCommand, ''),
			@cThisSubject = left('Job step ' + c.stepName + ' of job ' + b.jobName + ' failed at ' + convert(varchar(20), a.ymd, 120) + '.', 300),
			@cJobName = b.jobName
			from jobStepHistory a (nolock)
			join dm_serverJobs b (nolock) on a.ukey_job = b.ukey
				and b.ukey_server = @nUkeyServer
			join dm_serverJobSteps c (nolock) on a.ukey_jobStep = c.ukey
				and a.ukey_job = c.ukey_job
				and c.ukey_server = @nUkeyServer
			where a.ukey_server = @nUkeyServer
				and a.isSuccess = 0
				and a.ymd >= dateAdd(minute, -@nMinutesBackToLook, getDate())
				and a.ukey > @nThisUkey
				and a.ukey_jobHistory in (
					select distinct ukey
						from jobHistory (nolock)
						where ukey_server = @nUkeyServer
							and isSuccess = 1
							and ymd >= dateAdd(minute, -@nMinutesBackToLook, getDate())
					)

		if @cJobName like '%trim history%'
			or @cJobName like '%eventlog check%'
			or @cJobName like '%fragmentation check%'
			or @cJobName like '%configuration check%'
			or @cJobName like '%detailed check%'
			or @cJobName like '%maintain report metadata%'
			or @cJobName like '%integrity check%'
			or @cJobName like '%import weblogs%'
			or @cJobName like '%monitor sql objects%'
			or @cJobName like '%monitor sql statistics%'
			or @cJobName like '%monitor table sizes%'
			or @cJobName like '%monitor indexing%'
			or @cJobName like '%monitor installed%'
			or @cJobName like '%monitor myself%'
			or @cJobName like 'maintenance%'
			or @cJobName like '%mart%'
			or @cJobName like '%backup%'
			or @cJobName like '%production connections%'
			or @cJobName like '%execution statistics%'
			set @bIsSystemJob = 1
		else
			set @bIsSystemJob = 0

		insert into #results (ymd, subject, message, severity, isJobFailure) values (@dJobFailure, @cThisSubject, @cThisMessage, case when @bIsSystemJob = 1 then 3 else 2 end, 1)
	end

	insert into #results (ymd, serverName, subject, message, severity, isJobFailure)
	select min(ymd) as ymd, serverName, 'SQLAgent service does not appear to be running', max(message), 2, 0
		from #results
		where isJobFailure = 1
			and message like '%xp_sqlagent_enum_jobs%'
			and message like '%the object has no columns%'
		group by serverName

	delete from #results
		where isJobFailure = 1
			and subject <> 'SQLAgent service does not appear to be running'
			and serverName in (
				select distinct serverName
					from #results
					where isJobFailure = 1
						and subject = 'SQLAgent service does not appear to be running'
				)

	update dm_servers with (rowlock)
		set isSQLAgentServiceRunning = 0
		where serverName in (
			select distinct serverName
				from #results
				where isJobFailure = 1
					and subject = 'SQLAgent service does not appear to be running'
			)

--	delete from #results
--		where isJobFailure = 1
--			and subject like '%monitor websites%'
--			and message like '%sql server does not exist%'

	-- insert into hist_monitorBigBrother (stepName) values ('Regular job alerts generated')

	--**************************************************************************************************************************
	-- if the automation job fails, check which server it conked on
	--**************************************************************************************************************************


	--declare @cBuffer varchar(8000)
	--declare @nUkey int
	--declare @dStartTime dateTime
	--declare @dEndTime dateTime
	--declare @nUkeyGroup int
	--declare @nNumFailure int
	--declare @cThisMessage varchar(8000)
	--declare @cThisSubject varchar(8000)
	--declare @nUkeyServer int
	--declare @bSuccess bit

	--set @nUkeyServer = -1

	select
		identity(int) as ukey,
		ukey_group, serverName, runGUID,
		min(ukey) as ukey_start,
		max(ukey) as ukey_end,
		min(ymd) as startTime,
		max(ymd) as endTime,
		max(case when stepName like 'END%' then 1 else 0 end) as isSuccess,
		convert(bit, 0) as isFailure,
		convert(bit, 1) as isRunning,
		dateDiff(second, min(ymd), max(ymd)) as runningSeconds,
		convert(varchar(8000), null) as runHistory,
		convert(varchar(8000), null) as jobHistory
		into #detailedChecks
		from notificationLog_history (nolock)
		where ukey_group is not null
		group by ukey_group, serverName, runGUID

	-- if there is no success message, and the next iteration has already run, record a failure
	update a
		set isFailure =	1
		from #detailedChecks a
		join #detailedChecks b on a.ukey_group = b.ukey_group
			and a.isSuccess = 0
			and b.startTime > a.startTime
		where a.runGUID is not null

	-- these belong to the examineAllServers proc, and are administrative
	delete from #detailedChecks where runGUID is null

	update #detailedChecks set isRunning = 1 where isSuccess = 0 and isFailure = 0
	update #detailedChecks set isRunning = 0 where isSuccess = 1 or isFailure = 1

	-- get average runtimes
	select ukey_group, serverName, avg(convert(decimal(10,2), runningSeconds)) as avgRuntime
		into #runtimeHistory
		from #detailedChecks
		where isSuccess = 1
		group by ukey_group, serverName
		having count(*) >= 2

	select
		a.serverName,
		sum(case when isSuccess = 0 then 1 else 0 end) as numFailures,
		max(case when isSuccess = 0 then startTime else null end) as latestFailure,
		max(case when isSuccess = 1 then startTime else null end) as latestSuccess
		into #failingServers
		from #detailedChecks a
		join dm_servers b (nolock) on a.serverName = b.serverName
			and b.detailedCheck = 1
		where startTime >= dateAdd(minute, -60, getDate())
		group by a.serverName
		having sum(case when isSuccess = 1 then 1 else 0 end) = 0
			and sum(case when isSuccess = 0 then 1 else 0 end) >= 5
			and (
				max(case when isSuccess = 0 then startTime else null end) > max(case when isSuccess = 1 then startTime else null end)
				or max(case when isSuccess = 1 then startTime else null end) is null
				)

	set @nNumFailure = @@rowcount

	-- disable further checks of any server that consistently fails
	if @nNumFailure > 0 and 3=4 -- CG disabling this because we can't be trusted to pay attention to critical alerts
	begin
		set @cThisSubject = 'SQL Detailed checks disabled for ' + convert(varchar(20), @nNumFailure) + ' failing servers.'
		set @cThisMessage = ''

		select @cThisMessage = @cThisMessage + serverName + ': ' + convert(varchar(20), numFailures) + ' failures.<br>'
			from #failingServers

		insert into #results (serverName, subject, message, severity)
		select serverName,
			'SQL Detailed Checks disabled after ' + convert(varchar(20), numFailures) + ' consecutive failures' as subject,
			'SQL Detailed Checks disabled after ' + convert(varchar(20), numFailures) + ' consecutive failures.<br>' +
				'Last success: ' + isnull(convert(varchar(20), latestSuccess, 120), 'N/A') + '<br>' +
				'Last failure: ' + isnull(convert(varchar(20), latestFailure, 120), 'N/A')	as message,
			1
			from #failingServers

		update dm_servers with (rowlock)
			set detailedCheck = 0
			from dm_servers a
			join #failingServers b on a.serverName = b.serverName
	end

	delete from #detailedChecks where startTime < dateAdd(minute, -30, getDate())

	-- no need to build buffer history for these
	-- what remains will either be running, or failed
--	delete from #detailedChecks where isSuccess = 0

	-- get rid of any running checks that have not exceeded historical runtimes
	delete #detailedChecks
		from #detailedChecks a
		join #runtimeHistory b on a.serverName = b.serverName
			and a.ukey_group = b.ukey_group
		where a.isRunning = 1
			and (a.runningSeconds < b.avgRuntime * 4
				or a.runningSeconds < 60*5)

	set @cBuffer = ''
	set @nUkey = 0

	while exists (select top 1 ukey from #detailedChecks where ukey > @nUkey)
	begin
		select top 1
			@nUkey = ukey,
			@dStartTime = startTime,
			@dEndTime = endTime,
			@nUkeyGroup = ukey_group
			from #detailedChecks
			where ukey > @nukey
			order by ukey

		set @cBuffer = ''

		select
			@cBuffer = left(@cBuffer +
				stepName + ' (' + convert(varchar(20), b.ymd, 120) + ')' +
				case when b.ukey = ukey_end and isSuccess = 0 then char(13) + replicate('=', 20) + char(13) + stepData else '' end + char(13), 8000)
			from #detailedChecks a
			join notificationLog_history b (nolock) on a.ukey_group = b.ukey_group
				and a.serverName = b.serverName
				and a.runGUID = b.runGUID
			where a.ukey = @nUkey
			order by b.ukey

		update #detailedChecks set runHistory = @cBuffer where ukey = @nUkey

		-- if it finished, loop!
		if charindex('END (', @cBuffer) > 0
			delete from #detailedChecks where ukey = @nUkey
		else
		begin

			set @cBuffer = ''

			select
				@cBuffer = left(@cBuffer + stepOutcome, 8000)
				from dm_serverJobs a (nolock)
				join dm_serverJobSteps b (nolock) on a.ukey = b.ukey_job
				join jobHistory c (nolock) on a.ukey = c.ukey_job
					and c.ymd <= @dStartTime
					and dateAdd(second, c.runningSeconds+15, c.ymd) >= @dEndTime
				join dm_serverGroups d (nolock) on rtrim(ltrim(substring(a.jobName, charindex('-', a.jobName) + 1, 99))) = d.groupName
					and d.ukey = @nUkeyGroup
				join jobStepHistory e (nolock) on a.ukey = e.ukey_job
					and c.ukey = e.ukey_jobHistory
				where a.ukey_server = @nUkeyServer
					and a.jobName like '%sql detailed check%'

			set @bSuccess = (
				select
					top 1 c.isSuccess
					from dm_serverJobs a (nolock)
					join dm_serverJobSteps b (nolock) on a.ukey = b.ukey_job
					join jobHistory c (nolock) on a.ukey = c.ukey_job
						and c.ymd <= @dStartTime
						and dateAdd(second, c.runningSeconds+15, c.ymd) >= @dEndTime
					join dm_serverGroups d (nolock) on rtrim(ltrim(substring(a.jobName, charindex('-', a.jobName) + 1, 99))) = d.groupName
						and d.ukey = @nUkeyGroup
					where a.ukey_server = @nUkeyServer
						and a.jobName like '%sql detailed check%'
				)

			update #detailedChecks
				set jobHistory = @cBuffer
				where ukey = @nUkey

			set @cBuffer = ''
			set @cBuffer = (
				select top 1 [message]
					from notificationLog (nolock)
					where serverName = (select top 1 serverName from dm_servers (nolock) where ukey = @nUkeyServer)
						and ymd >= @dStartTime
						and ymd <= @dEndTime
				)

			update #detailedChecks
				set jobHistory = isnull(jobHistory, '') + isnull('<br>' + @cBuffer, '')
				where ukey = @nUkey

			-- this message won't be very helpful, so don't bother sending it
			if (select isnull(jobHistory, '') from #detailedChecks where ukey = @nUkey) = ''
				delete from #detailedChecks where ukey = @nUkey and isFailure = 1
		end
	end

	delete from #detailedChecks where jobHistory like '%changed since it was compiled%'

	-- these should be failures and long running detailed check jobs.
	insert into #results (serverName, subject, message, severity)
	select
		a.serverName,
		'Detailed check ' +
			'of ' + a.serverName + ' ' +
			'@ ' + right(convert(varchar(20), a.startTime, 120), 8) + ' ' +
			case when a.isSuccess = 0 and a.isRunning = 0
				then 'FAILED.'
				else 'running ' + convert(varchar(20), dateDiff(second, a.startTime, getDate())) + 's.'
				end
			as subject,
		left(
			'Detailed check ' +
				'of ' + a.serverName + ' ' +
				'@ ' + right(convert(varchar(20), a.startTime, 120), 8) + ' ' +
				case when a.isSuccess = 0 and a.isRunning = 0
					then 'FAILED.'
					else 'running ' + convert(varchar(20), dateDiff(second, a.startTime, getDate())) + 's.'
					end +
				char(13) + char(13) +
				'Average Server Runtime: ' + isnull(convert(varchar(20), convert(decimal(10,2), b.avgRuntime)), 'N/A') + char(13) +
				'Job Status: ' + char(13) +
				isnull(a.jobHistory, 'N/A') + char(13) + char(13) +
				'Run History: ' + char(13) +
				isnull(a.runHistory, 'N/A'),
			8000) as message,
		case
			when a.isSuccess = 0 and a.isRunning = 0 and ISNULL(a.jobHistory, '') not like '%invalid object name%' then
				-- here, we know it's important
				case
					-- if the server has already failed once, this is a bigger deal
					when a.serverName in (select servername from #failingServers where numFailures >= 1) then 1
					-- if this is the first failure, we can deprioritize it somewhat
					else 2
					end
			else 3
			end as severity
		from #detailedChecks a
		left outer join #runtimeHistory b on a.ukey_group = b.ukey_group
			and a.serverName = b.serverName
		join dm_servers c (nolock) on a.serverName = c.serverName
			and isnull(c.ignoreTimeouts, 1) = 0
		where a.isFailure = 1
			or (
				-- it's long running
				b.serverName is not null
				and dateDiff(second, a.startTime, getDate()) > 500
				)

	drop table #failingServers


	-- if we changed the proc, don't send any alerts
	if exists (select top 1 ukey from notificationLog (nolock) where ymd >= dateAdd(minute, -15, getDate()) and message like '%changed since it was compiled%')
		delete from #results where subject like 'detailed check of%'

	-- only send the alert once every 10 minutes
	delete #results
		from #results a
		join notificationLog b (nolock) on a.serverName = b.serverName
			and b.subject like '%detailed check of%running%'
			and b.ymd >= dateAdd(minute, -10, getDate())
		where a.subject like 'detailed check of%'

	drop table #detailedChecks
	drop table #runtimeHistory

	-- insert into hist_monitorBigBrother (stepName) values ('Automation job alerts created')

	--*********************************************************************************************************************
	-- Drive space
	--*********************************************************************************************************************

	CREATE TABLE #drives (ukey int identity, driveLetter varchar(1), freeSpace int NULL)

	INSERT #drives (driveLetter, freeSpace)
	EXEC master.dbo.xp_fixeddrives

	update #drives
		set freeSpace = (freeSpace / 10) * 10

	insert into #results (message, severity, subject, isDriveSpace)
	select 'Drive ' + driveLetter + ' is down to ' + convert(varchar(100), freeSpace) + 'mb free.',
		1 as severity,
		'Drive ' + driveLetter + ' is down to ' + convert(varchar(100), freeSpace) + 'mb free.' as subject,
		1 as isDriveSpace
		from #drives
		where freeSpace < 20600

	insert into drivespaceLog (serverName, driveLetter, driveSpace)
	select @@servername, driveLetter, freeSpace
		from #drives

	DROP TABLE #drives


	-- insert into hist_monitorBigBrother (stepName) values ('Drive space checked')

	--*********************************************************************************************************************
	-- Log file size
	--*********************************************************************************************************************

	set @dLastCheck = (select max(ymd) from databaseFileSizeLog (nolock) where serverName = @@servername)

	if isnull(@dLastCheck, '') = '' or dateDiff(minute, @dLastCheck, getDate()) > 90
	begin
		declare @cThisDatabase varchar(100)

		create table #databaseNames (dbname varchar(100))
		create table #fileSizes (dbname varchar(100), objectname varchar(100), fileName varchar(100), size bigint, isLog bit default 0, fileID int)

		insert into #databaseNames
		select [name]
			from master.dbo.sysdatabases (nolock)
			where [name] not in ('master', 'model', 'msdb', 'northwind')
				and (status & 32) <> 32 -- loading
				and (status & 64) <> 64 -- prerecovery
				and (status & 128) <> 128 -- recovery
				and (status & 512) <> 512 -- offline
				and (status & 4096) <> 4096 -- single user

		while exists (select top 1 * from #databaseNames)
		begin
			select top 1 @cThisDatabase = dbName from #databaseNames
			set @cSQLString = 'SELECT ' +
				'''' + @cThisDatabase + ''' as dbname, ' +
				'left(name, 100) AS objectName, ' +
				'left(fileName, 100) AS fileName, ' +
				'([size]*8)/1024, fileID ' +
				'FROM [' + @cThisDatabase + '].dbo.sysfiles '

			begin try
				insert into #fileSizes (dbname, objectName, fileName, size, fileID)
				exec sp_executeSQL @cSQLString
			end try
			begin catch
				if error_message() like '%in the middle of a restore%'
				begin
					delete from #databaseNames where dbName = @cThisDatabase
					continue
				end
			end catch

			delete from #databaseNames where dbName = @cThisDatabase
		end
		drop table #databaseNames

		update #fileSizes
			set isLog = 1
			where objectName like '%log%' or fileName like '%log%'

		insert into databaseFileSizeLog (serverName, dbname, objectname, [fileName], [size], isLog, fileID)
		select @@serverName, dbName, objectName, [fileName], [size], isLog, fileID
			from #fileSizes

		insert into #results (message, severity, subject, isLogSize)
		select 'Database ' + isnull(rtrim(dbName), '' ) + ' ' +
				'size (' + convert(varchar(20), totalSize) + 'mb) ' +
				'is about to reach the MSDE cap of 2000mb.',
			3 as severity,
			'Database ' + isnull(rtrim(dbName), '' ) + ' is about to reach MSDE limits.',
			1 as isLogSize
			from (
				select dbName,
					sum([size]) as totalSize
					from #fileSizes
					where isLog = 0
					group by dbname
				) a
			where totalSize >= 1800
				and @cVersion like '%desktop engine%'

		drop table #fileSizes
	end

	-- insert into hist_monitorBigBrother (stepName) values ('Log size checked')

	--*********************************************************************************************************************
	-- Check on service monitor
	--*********************************************************************************************************************
	insert into #results (message, severity, subject)
	select 'Error checking services on ' + isnull(serverName, 'N/A') + '.' + char(13) + char(13) +
			isnull(serviceName, 'N/A') + char(13) + char(13) +
			'Further service checks DISABLED.' as message,
		3 as severity,
		'Service check error for ' + isnull(serverName, 'N/A') + ' at ' + right(convert(varchar(20), ymd, 120), 8) as subject
		from serviceLog (nolock)
		where ymd >= dateAdd(minute, -@nMinutesBackToLook, getDate())
			and (
				(serviceName like '%SQL Native Client%'
					and serviceName not like '%sspi content%'
					and serviceName not like '%Unable to complete login%'
					and serviceName not like '%unable to establish connection%'
				)
			)

	update dm_servers with (rowlock)
		set serviceCheck = 0
		from dm_servers a
		join (
			select isnull(serverName, '') as serverName
				from serviceLog  (nolock)
				where ymd >= dateAdd(minute, -@nMinutesBackToLook, getDate())
					and (
						(serviceName like '%SQL Native Client%'
							and serviceName not like '%sspi content%'
							and serviceName not like '%Unable to complete login%'
							and serviceName not like '%unable to establish connection%'
						)
					)
			) b on a.serverName = b.serverName

	-- insert into hist_monitorBigBrother (stepName) values ('Service monitor checked')

	--*********************************************************************************************************************
	-- Check on the configuration monitor
	--*********************************************************************************************************************

	if exists (select top 1 [name] from master..sysdatabases where [name] = 'Configuration')
	begin
		insert into #results (subject, message, severity, serverName)
		select
			'Server architecture is not set',
			'Server architecture is required for WMI to connect; currently it is set to "' + isnull(convert(varchar(20), architecture), 'N/A') + '".',
			2, serverName
			from dm_servers (nolock)
			where isEnabled = 1
				and configurationCheck = 1
				and isnull(architecture, '') not in (32, 64)

		select g.ukey as ukey_server, a.serverName, c.groupName, isnull(a.message, 'N/A') as notes, a.ymd,
			isnull(g.lastConfigurationCheck, dateAdd(week, -3, getDate())) as lastConfigurationCheck,
			convert(int, dateDiff(minute, a.ymd, getDate()) / 5) * 5 as minutesStuck,
			e.jobName as jobName,
			f.startTime
			into #stuckConfigCheck
			from configuration..runs_log a (nolock)
			join (
				select ukey_group, max(ukey) as maxUkey
					from configuration..runs_log (nolock)
					group by ukey_group
				) b on a.ukey_group = b.ukey_group
					and a.ukey = b.maxUkey
			join dm_serverGroups c on a.ukey_group = c.ukey

			join dm_serverJobs e on e.jobName = 'Configuration Check - ' + c.groupName
			join #runningJobs f on e.job_id = f.job_id

			join dm_servers g (nolock) on a.serverName = g.serverName

			where a.serverName is not null
				and isnull(a.message, '') <> 'END'
				and dateDiff(minute, a.ymd, getDate()) > 45
				and e.jobName is not null

		insert into #results (subject, message, severity, serverName)
		select
			'Job "' + jobName + '" has been stuck on ' + serverName + ' for ' + convert(varchar(20), minutesStuck) + ' minutes (since ' + convert(varchar(19), ymd, 120) + ').' as subject,
			'Job "' + jobName + '" has been stuck on ' + serverName + ' for ' + convert(varchar(20), minutesStuck) + ' minutes (since ' + convert(varchar(19), ymd, 120) + ').' + char(13) + char(13) +
				'Step       : ' + notes + char(13) +
				'Last Check : ' + convert(varchar(19), lastConfigurationCheck, 120)-- + char(13) +
				as message,
			3 as severity, serverName
			from #stuckConfigCheck

--		-- set the server to sleep that stuck us
--		update dm_servers with (rowlock)
--			set configurationCheckSleepUntil = dateAdd(hour, 2, getDate())
--			from dm_servers a
--			join #stuckConfigCheck b on a.serverName = b.serverName

		set @cThisJob = ''

		while exists (select top 1 jobName from #stuckConfigCheck where jobName > @cThisJob and minutesStuck > 60)
		begin
			select top 1 @cThisJob = jobName ,
				@dStartTime = startTime
				from #stuckConfigCheck
				where jobName > @cThisJob
					and minutesStuck > 60
				order by jobName

			if object_id('scheduler.dbo.jobs') is null	-- not the 2010 Scheduler database
			begin
				if convert(int, serverproperty('EngineEdition')) = 4	-- Express: SQL Free Agent
					exec Scheduler.dbo.sp_stop_job @job_name = @cThisJob
				else
					exec msdb..sp_stop_job @job_name = @cThisJob
			end
			else
			begin
				set @nUkeyJob = (select top 1 ukey from scheduler.dbo.jobs where jobName = @cThisJob)

				exec scheduler.dbo.pr_job_stop @nUkeyJob
				exec scheduler.dbo.pr_job_start @nUkeyJob
			end

			insert into #results (message, severity, subject) values
				(
					'Job ' + @cThisJob + ', started at ' + convert(varchar(20), @dStartTime) + ', sent a STOP command at ' + convert(varchar(20), getDate(), 120) + '.',
					3,
					'Job ' + @cThisJob + ', started at ' + convert(varchar(20), @dStartTime) + ', sent a STOP command.')
		end

		drop table #stuckConfigCheck
	end

	-- insert into hist_monitorBigBrother (stepName) values ('Configuration monitor checked')

	--*********************************************************************************************************************
	-- Check on the event log monitor stuckness
	--*********************************************************************************************************************

	insert into #results (subject, message, severity, serverName)
	select
		'Server architecture is not set',
		'Server architecture is required for Windows EventLog Checks; currently it is set to "' + isnull(convert(varchar(20), architecture), 'N/A') + '".',
		2, serverName
		from dm_servers (nolock)
		where isEnabled = 1
			and eventLogCheck = 1
			and isnull(architecture, '') not in (32, 64)

	select g.ukey as ukey_server, a.serverName, c.groupName, isnull(notes, 'N/A') as notes, a.ymd,
		isnull(g.lastEventLogCheck, dateAdd(week, -3, getDate())) as lastEventLogCheck,
		convert(int, dateDiff(minute, a.ymd, getDate()) / 5) * 5 as minutesStuck,
		e.jobName as jobName,
		f.startTime
		into #stuckEventLogCheck
		from eventLog_history a (nolock)
		join (
			select ukey_group, max(ukey) as maxUkey
				from eventLog_history (nolock)
				group by ukey_group
			) b on a.ukey_group = b.ukey_group
				and a.ukey = b.maxUkey
		join dm_serverGroups c on a.ukey_group = c.ukey

		join dm_serverJobs e on e.jobName = 'EventLog Check - ' + c.groupName
		join #runningJobs f on e.job_id = f.job_id

		join dm_servers g (nolock) on a.serverName = g.serverName

		where a.serverName is not null
			and isnull(a.notes, '') not like '%Examination Completed%'
			and dateDiff(minute, a.ymd, getDate()) > 60
			and e.jobName is not null

--	insert into #results (subject, message, severity, serverName)
--	select
--		'Job "' + jobName + '" has been stuck on ' + serverName + ' for ' + convert(varchar(20), minutesStuck) + ' minutes (since ' + convert(varchar(19), ymd, 120) + ').' as subject,
--		'Job "' + jobName + '" has been stuck on ' + serverName + ' for ' + convert(varchar(20), minutesStuck) + ' minutes (since ' + convert(varchar(19), ymd, 120) + ').' + char(13) + char(13) +
--			'Step       : ' + notes + char(13) +
--			'Last Check : ' + convert(varchar(19), lastEventLogCheck, 120) --+ char(13) +
--			as message,
--		2 as severity, serverName
--		from #stuckEventLogCheck

	-- set the server to sleep that stuck us
	update dm_servers with (rowlock)
		set eventLogCheckSleepUntil = dateAdd(hour, 1, getDate()),
			lastEventLogCheck = case when dateDiff(day, a.lastEventLogCheck, getDate()) > 7 then dateAdd(week, -1, getDate()) else a.lastEventLogCheck end
		from dm_servers a
		join #stuckEventLogCheck b on a.serverName = b.serverName

	set @cThisJob = ''

	while exists (select top 1 jobName from #stuckEventLogCheck where jobName > @cThisJob)
	begin
		select top 1 @cThisJob = jobName
			from #stuckEventLogCheck
			where jobName > @cThisJob
			order by jobName

		if object_id('scheduler.dbo.jobs') is null	-- not the 2010 Scheduler database
		begin
			if convert(int, serverproperty('EngineEdition')) = 4	-- Express: SQL Free Agent
				exec Scheduler.dbo.sp_stop_job @job_name = @cThisJob
			else
				exec msdb..sp_stop_job @job_name = @cThisJob
		end
		else
		begin
				set @nUkeyJob = (select top 1 ukey from scheduler.dbo.jobs where jobName = @cThisJob)

				exec scheduler.dbo.pr_job_stop @nUkeyJob
				exec scheduler.dbo.pr_job_start @nUkeyJob
		end
--		insert into #results (message, severity, subject) values
--			(
--				'Job ' + @cThisJob + ', started at ' + convert(varchar(20), @dStartTime) + ', sent a STOP command at ' + convert(varchar(20), getDate(), 120) + '.',
--				2,
--				'Job ' + @cThisJob + ', started at ' + convert(varchar(20), @dStartTime) + ', sent a STOP command.')
	end

	drop table #stuckEventLogCheck

	-- insert into hist_monitorBigBrother (stepName) values ('EventLog monitor checked')

	--*********************************************************************************************************************
	-- Check on event log monitor failures
	--*********************************************************************************************************************

	select serverName,
		replace(notes, serverName + ': ', '') as notes,
		count(*) as numFailures,
		min(ymd) as earliest,
		max(ymd) as latest,
		convert(bit, 0) as disableChecks
		into #eventLogFailures
		from eventLog_history (nolock)
		where notes like '%error%'
			and charindex('type=error', notes) = 0
			and charindex(':', notes) > 0
			and ymd >= dateAdd(hour, -2, getDate())
			and notes not like '%Timeout expired %'
			and notes not like '%object required%'
			and notes not like '%only one usage%'
			and notes not like '%row of size%'
		group by serverName, notes

	update #eventLogFailures
		set disableChecks = 1
		from #eventLogFailures a
		join (
			select serverName, sum(numFailures) as numFailures
				from #eventLogFailures
				where notes not like '%timeout%'
				group by serverName
				having sum(numfailures) >= 10
			) b on a.serverName = b.serverName

	-- if it's successfully read since the last failure, do not disable
	update #eventLogFailures
		set disableChecks = 0
		from #eventLogfailures a
		join (
			select computerName, max(monitorDate) as ymd
				from eventLog (nolock)
				where monitorDate >= dateAdd(minute, -90, getDate())
				group by computerName
			) b on a.serverName = b.computerName
				and a.latest < b.ymd
		where a.disableChecks = 1

	delete #eventLogFailures
		from #eventLogFailures a
		join dm_servers b on a.serverName = b.serverName
			and b.eventLogCheck = 0

	insert into notificationLog_stage (subject, message, severity, isEventLog, serverName)
	select
		'EventLog checks have failed ' + convert(varchar(20), sum(numFailures)) + ' times for ' + serverName + ' at ' + right(convert(varchar(20), max(latest), 120), 8) as subject,
		'Server ' + serverName + ' has experienced ' + convert(varchar(20), sum(numFailures)) + ' failures between ' + convert(varchar(20), min(earliest), 120) + ' and ' + convert(varchar(20), max(latest), 120) + '. ' +
			'As a result, further Event Log checks have been DISABLED.<br><br>' +
			'The observed error was: ' + isnull(max(notes), '') as message,
		2 as severity,
		1 as isEventLog,
		serverName
		from #eventLogFailures
		where disableChecks = 1
		group by serverName

--	-- put the benign ones to sleep for a bit
--	update dm_servers
--		set eventLogCheckSleepUntil = dateAdd(hour, 1, getDate())
--		from dm_servers a
--		join #eventLogFailures b on a.serverName = b.serverName

--	insert into eventLog_history (notes, ukey_group) values ('Failures checked for', @nUkeyGroup)

	update dm_servers with (rowlock)
		set eventLogCheck = 0
		from dm_servers a
		join #eventLogFailures b on a.serverName = b.serverName
			and b.disableChecks = 1
		where a.eventLogCheck = 1

--	insert into eventLog_history (notes, ukey_group) values ('Servers disabled', @nUkeyGroup)


	--*********************************************************************************************************************
	-- CPU and Disk queues
	--*********************************************************************************************************************

	if exists (select top 1 settingValue from dm_settings (nolock) where settingName = 'Watch SQLBeat CPU and Disk queues' and settingValue = '1')
	begin
		create table #cpuTasks (cpuNumber varchar(20), currentTasks int, waitingTasks int)

		insert into #cpuTasks (cpuNumber, currentTasks, waitingTasks)
		select scheduler_id as cpuNumber, current_tasks_count as currentTasks, runnable_tasks_count as waitingTasks	from sys.dm_os_schedulers where scheduler_id < 255

		insert into #results (severity, subject, message)
		select
			3,
			'CPU ' + convert(varchar(20), cpuNumber) + ' has ' + convert(varchar(20), waitingTasks) + ' tasks waiting.',
			'Time: ' + convert(varchar(20), getDate(), 120) + ' <br>' +
				'CPU ' + convert(varchar(20), cpuNumber) + ' has ' + convert(varchar(20), currentTasks) + ' tasks running and ' + convert(varchar(20), waitingTasks) + ' tasks waiting.'
			from #cpuTasks
			where waitingTasks > 1

		drop table #cpuTasks

		--***************************************************************************************************
		-- Disk IO Waiting to complete

		create table #waitingIO (ukey int identity, databaseName varchar(500), fileID int, numRequests int, msWaiting bigint)

		insert into #waitingIO (databaseName, fileID, numRequests, msWaiting)
		select
			a.[name] as databaseName,
			b.file_id as fileID,
			count(*) as numRequests,
			sum(io_pending_ms_ticks) as msWaiting
			from master..sysdatabases a (nolock)
			join (
				select
					database_id, file_id, io_stall, io_pending_ms_ticks, scheduler_address
					from sys.dm_io_virtual_file_stats(NULL, NULL) t1
					join sys.dm_io_pending_io_requests as t2 on t1.file_handle = t2.io_handle
				) b on a.dbid = b.database_id
			group by a.[name], b.file_id
			order by a.[name], b.file_id

		insert into #results (severity, subject, message)
		select
			-- weight based on how long
			3 as severity,
			convert(varchar(20), a.numRequests) + ' requests waiting for ' + convert(varchar(20), a.msWaiting) + 'ms on "' + isnull(left(b.filePath, 3), 'N/A') + '"' as subject,
			'Time: ' + convert(varchar(20), getDate(), 120) + '<br>' +
				'Database ' + a.databaseName + ' has ' + convert(varchar(20), a.numRequests) + ' requests waiting for ' + convert(varchar(20), a.msWaiting) + 'ms on "' + isnull(b.filePath, 'N/A') + '"' as message
			from #waitingIO a
			left outer join (
				select
					distinct dbName as databaseName, fileID, fileName as filePath
					from databaseFileSizeLog (nolock)
					where serverName = @@serverName
						and ymd >= dateAdd(hour, -6, getDate())
				) b on a.databaseName = b.databaseName
					and a.fileID = b.fileID
			where a.msWaiting >= 5000 -- or a.numRequests >= 2

		drop table #waitingIO
	end


	--*********************************************************************************************************************
	-- Send output to the notification system
	--*********************************************************************************************************************

	-- automatically deprioritize all issues
	insert into notificationLog_stage (message, severity, subject,
		isJobFailure, isLogShippingJobFailure, isLongRunningJob, isBlocking, isLongRunningProcess,
		isDriveSpace, isLogSize, isEventLog, serverName, ymd)
	select message,
		severity,
		subject,
		isJobFailure, isLogShippingJobFailure, isLongRunningJob, isBlocking, isLongRunningProcess,
		isDriveSpace, isLogSize, isEventLog, isnull(serverName, @@serverName), ymd
		from #results

	if suser_sname() = 'CORP\admin'
		select * from #results

	drop table #results
	drop table #runningJobs

	drop table #userActivity
	drop table #processes

	drop table #locks
	drop table #lockSummary
	drop table #lockresults
	drop table #junkString
	drop table #runningJobs_temp
	-- insert into hist_monitorBigBrother (stepName) values ('Alerts sent')

end
GO
IF OBJECT_ID(N'dbo.pr_monitorJobIntervals') IS NOT NULL DROP PROCEDURE [dbo].[pr_monitorJobIntervals]
GO
/****** Object:  StoredProcedure [dbo].[pr_monitorJobIntervals]    Script Date: 11/6/2026 9:52:52 AM ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE procedure [dbo].[pr_monitorJobIntervals]
as
begin
	declare @cSQLString nvarchar(4000)
	declare @cCommandNotes varchar(8000)
	declare @nUkeyJob int
	create table #commands (commandText varchar(2000), commandNotes varchar(8000))

	-- The 2010 Scheduler database kept its own job tables. SQL Free Agent, which has replaced it, keeps
	-- jobs in msdb like SQL Server Agent, so it takes the msdb branch below.
	if object_id('scheduler.dbo.jobs') is not null
	begin
		declare @jobsToStart table (ukey_job int)

		insert into @jobsToStart
		select ukey
			from scheduler.dbo.jobs (nolock)
			where isEnabled = 1
				and dateDiff(minute, nextRun, getDate()) > 60
				and ukey not in (select distinct ukey_job from scheduler.dbo.jobHistory (nolock) where ymd >= dateAdd(hour, -12, getDate()))

		insert into @jobsToStart
		select ukey
			from scheduler.dbo.jobs (nolock)
			where isEnabled = 1
				and isnull(currentStatus, '') = 'Running'
				and ukey not in (select distinct ukey_job from scheduler.dbo.jobHistory (nolock) where ymd >= dateAdd(hour, -12, getDate()))


		set @nUkeyJob = 0

		while exists (select top 1 ukey_job from @jobsToStart where ukey_job > @nUkeyJob)
		begin
			select top 1
				@nUkeyJOb = ukey_job
				from @jobsToStart
				where ukey_job > @nUkeyJob
				order by ukey_job

			exec scheduler.dbo.pr_job_stop @nUkeyJob
			exec scheduler.dbo.pr_job_start @nUkeyJob
		end

		--*******************************************************************************************************************
		-- SQL Detailed Check

		insert into #commands (commandText, commandNotes)
		select 'EXEC scheduler.dbo.pr_job_disable ' + convert(varchar(100), ukey), 'Disabling SQL Detailed Check for ' + a.groupName
			from (
				select a.groupName, b.ukey, jobName, count(distinct c.ukey) as numServers
					from dm_serverGroups a (nolock)
					join (
						select ukey, jobName, substring(jobName, charindex(' - ', jobName) + 3, 100) as groupName
							from scheduler..jobs  (nolock)
							where jobName like '%sql detailed%'
								and isEnabled = 1
						) b on a.groupName = b.groupName
					left outer join dm_servers c (nolock) on a.ukey = c.ukey_group
						and c.detailedCheck = 1
						and c.isSQLBox = 1
						and c.isEnabled = 1
					group by a.groupName, b.ukey, jobName
					having count(distinct c.ukey) = 0
				) a

		insert into #commands (commandText, commandNotes)
		select 'EXEC scheduler.dbo.pr_job_enable ' + convert(varchar(100), ukey), 'Enabling SQL Detailed Check for ' + a.groupName
			from (
				select a.groupName, b.ukey, jobName, count(distinct c.ukey) as numServers
					from dm_serverGroups a (nolock)
					join (
						select ukey, jobName, substring(jobName, charindex(' - ', jobName) + 3, 100) as groupName
							from scheduler..jobs  (nolock)
							where jobName like '%sql detailed%'
								and isEnabled = 0
						) b on a.groupName = b.groupName
					left outer join dm_servers c (nolock) on a.ukey = c.ukey_group
						and c.detailedCheck = 1
						and c.isSQLBox = 1
						and c.isEnabled = 1
					group by a.groupName, b.ukey, jobName
					having count(distinct c.ukey) > 0
				) a

		--*******************************************************************************************************************
		-- SQL Fragmentation Check

		insert into #commands (commandText, commandNotes)
		select 'EXEC scheduler.dbo.pr_job_disable ' + convert(varchar(100), ukey), 'Disabling SQL Fragmentation Check for ' + a.groupName
			from (
				select a.groupName, b.ukey, jobName, count(distinct c.ukey) as numServers
					from dm_serverGroups a (nolock)
					join (
						select ukey, jobName, substring(jobName, charindex(' - ', jobName) + 3, 100) as groupName
							from scheduler..jobs  (nolock)
							where jobName like '%sql fragmentation%'
								and isEnabled = 1
						) b on a.groupName = b.groupName
					left outer join dm_servers c (nolock) on a.ukey = c.ukey_group
						and c.fragmentationCheck = 1
						and c.isSQLBox = 1
						and c.isEnabled = 1
					group by a.groupName, b.ukey, jobName
					having count(distinct c.ukey) = 0
				) a

		insert into #commands (commandText, commandNotes)
		select 'EXEC scheduler.dbo.pr_job_enable ' + convert(varchar(100), ukey), 'Enabling SQL Fragmentation Check for ' + a.groupName
			from (
				select a.groupName, b.ukey, jobName, count(distinct c.ukey) as numServers
					from dm_serverGroups a (nolock)
					join (
						select ukey, jobName, substring(jobName, charindex(' - ', jobName) + 3, 100) as groupName
							from scheduler..jobs  (nolock)
							where jobName like '%sql fragmentation%'
								and isEnabled = 0
						) b on a.groupName = b.groupName
					left outer join dm_servers c (nolock) on a.ukey = c.ukey_group
						and c.fragmentationCheck = 1
						and c.isSQLBox = 1
						and c.isEnabled = 1
					group by a.groupName, b.ukey, jobName
					having count(distinct c.ukey) > 0
				) a

		--*******************************************************************************************************************
		-- SQL Integrity Check

		insert into #commands (commandText, commandNotes)
		select 'EXEC scheduler.dbo.pr_job_disable ' + convert(varchar(100), ukey), 'Disabling SQL Integrity Check for ' + a.groupName
			from (
				select a.groupName, b.ukey, jobName, count(distinct c.ukey) as numServers
					from dm_serverGroups a (nolock)
					join (
						select ukey, jobName, substring(jobName, charindex(' - ', jobName) + 3, 100) as groupName
							from scheduler..jobs  (nolock)
							where jobName like '%sql integrity%'
								and isEnabled = 1
						) b on a.groupName = b.groupName
					left outer join dm_servers c (nolock) on a.ukey = c.ukey_group
						and c.integrityCheck = 1
						and c.isSQLBox = 1
						and c.isEnabled = 1
					group by a.groupName, b.ukey, jobName
					having count(distinct c.ukey) = 0
				) a

		insert into #commands (commandText, commandNotes)
		select 'EXEC scheduler.dbo.pr_job_enable ' + convert(varchar(100), ukey), 'Enabling SQL Integrity Check for ' + a.groupName
			from (
				select a.groupName, b.ukey, jobName, count(distinct c.ukey) as numServers
					from dm_serverGroups a (nolock)
					join (
						select ukey, jobName, substring(jobName, charindex(' - ', jobName) + 3, 100) as groupName
							from scheduler..jobs  (nolock)
							where jobName like '%sql integrity%'
								and isEnabled = 0
						) b on a.groupName = b.groupName
					left outer join dm_servers c (nolock) on a.ukey = c.ukey_group
						and c.integrityCheck = 1
						and c.isSQLBox = 1
						and c.isEnabled = 1
					group by a.groupName, b.ukey, jobName
					having count(distinct c.ukey) > 0
				) a

		--*******************************************************************************************************************
		-- SQL Service Check

		insert into #commands (commandText, commandNotes)
		select 'EXEC scheduler.dbo.pr_job_disable ' + convert(varchar(100), ukey), 'Disabling SQL Services Check for ' + a.groupName
			from (
				select a.groupName, b.ukey, jobName, count(distinct c.ukey) as numServers
					from dm_serverGroups a (nolock)
					join (
						select ukey, jobName, substring(jobName, charindex(' - ', jobName) + 3, 100) as groupName
							from scheduler..jobs  (nolock)
							where jobName like '%sql service%'
								and isEnabled = 1
						) b on a.groupName = b.groupName
					left outer join dm_servers c (nolock) on a.ukey = c.ukey_group
						and c.serviceCheck = 1
						and c.isSQLBox = 1
						and c.isEnabled = 1
					group by a.groupName, b.ukey, jobName
					having count(distinct c.ukey) = 0
				) a

		insert into #commands (commandText, commandNotes)
		select 'EXEC scheduler.dbo.pr_job_enable ' + convert(varchar(100), ukey), 'Enabling SQL Services Check for ' + a.groupName
			from (
				select a.groupName, b.ukey, jobName, count(distinct c.ukey) as numServers
					from dm_serverGroups a (nolock)
					join (
						select ukey, jobName, substring(jobName, charindex(' - ', jobName) + 3, 100) as groupName
							from scheduler..jobs  (nolock)
							where jobName like '%sql service%'
								and isEnabled = 0
						) b on a.groupName = b.groupName
					left outer join dm_servers c (nolock) on a.ukey = c.ukey_group
						and c.serviceCheck = 1
						and c.isSQLBox = 1
						and c.isEnabled = 1
					group by a.groupName, b.ukey, jobName
					having count(distinct c.ukey) > 0
				) a

		--*******************************************************************************************************************
		-- Configuration Check

		insert into #commands (commandText, commandNotes)
		select 'EXEC scheduler.dbo.pr_job_disable ' + convert(varchar(100), ukey), 'Disabling WMI Configuration Check for ' + a.groupName
			from (
				select a.groupName, b.ukey, jobName, count(distinct c.ukey) as numServers
					from dm_serverGroups a (nolock)
					join (
						select ukey, jobName, substring(jobName, charindex(' - ', jobName) + 3, 100) as groupName
							from scheduler..jobs  (nolock)
							where jobName like '%configuration check%'
								and isEnabled = 1
						) b on a.groupName = b.groupName
					left outer join dm_servers c (nolock) on a.ukey = c.ukey_group
						and c.configurationCheck = 1
						and c.isEnabled = 1
					group by a.groupName, b.ukey, jobName
					having count(distinct c.ukey) = 0
				) a

		insert into #commands (commandText, commandNotes)
		select 'EXEC scheduler.dbo.pr_job_enable ' + convert(varchar(100), ukey), 'Enabling WMI Configuration Check for ' + a.groupName
			from (
				select a.groupName, b.ukey, jobName, count(distinct c.ukey) as numServers
					from dm_serverGroups a (nolock)
					join (
						select ukey, jobName, substring(jobName, charindex(' - ', jobName) + 3, 100) as groupName
							from scheduler..jobs  (nolock)
							where jobName like '%configuration check%'
								and isEnabled = 0
						) b on a.groupName = b.groupName
					left outer join dm_servers c (nolock) on a.ukey = c.ukey_group
						and c.configurationCheck = 1
						and c.isEnabled = 1
					group by a.groupName, b.ukey, jobName
					having count(distinct c.ukey) > 0
				) a

		--*******************************************************************************************************************
		-- Event Log Check

		insert into #commands (commandText, commandNotes)
		select 'EXEC scheduler.dbo.pr_job_disable ' + convert(varchar(100), ukey), 'Disabling Windows Event Log Check for ' + a.groupName
			from (
				select a.groupName, b.ukey, jobName, count(distinct c.ukey) as numServers
					from dm_serverGroups a (nolock)
					join (
						select ukey, jobName, substring(jobName, charindex(' - ', jobName) + 3, 100) as groupName
							from scheduler..jobs  (nolock)
							where jobName like '%eventlog check%'
								and isEnabled = 1
						) b on a.groupName = b.groupName
					left outer join dm_servers c (nolock) on a.ukey = c.ukey_group
						and c.eventLogCheck = 1
						and c.isEnabled = 1
					group by a.groupName, b.ukey, jobName
					having count(distinct c.ukey) = 0
				) a

		insert into #commands (commandText, commandNotes)
		select 'EXEC scheduler.dbo.pr_job_enable ' + convert(varchar(100), ukey), 'Disabling Windows Event Log Check for ' + a.groupName
			from (
				select a.groupName, b.ukey, jobName, count(distinct c.ukey) as numServers
					from dm_serverGroups a (nolock)
					join (
						select ukey, jobName, substring(jobName, charindex(' - ', jobName) + 3, 100) as groupName
							from scheduler..jobs  (nolock)
							where jobName like '%EventLog Check - All Servers%'
								and isEnabled = 0
						) b on a.groupName = b.groupName
					left outer join dm_servers c (nolock) on a.ukey = c.ukey_group
						and c.eventLogCheck = 1
						and c.isEnabled = 1
					group by a.groupName, b.ukey, jobName
					having count(distinct c.ukey) > 0
				) a

	end
	else
	begin

		--*******************************************************************************************************************
		-- SQL Detailed Check

		insert into #commands (commandText, commandNotes)
		select 'EXEC msdb.dbo.sp_update_job ''' + convert(varchar(100), job_id) + ''', @enabled = 0', 'Disabling SQL Detailed Check for ' + a.groupName
			from (
				select a.groupName, b.job_id, jobName, count(distinct c.ukey) as numServers
					from dm_serverGroups a (nolock)
					join (
						select job_id, [name] as jobName, substring([name], charindex(' - ', [name]) + 3, 100) as groupName
							from msdb..sysjobs  (nolock)
							where [name] like '%sql detailed%'
								and enabled = 1
						) b on a.groupName = b.groupName
					left outer join dm_servers c (nolock) on a.ukey = c.ukey_group
						and c.detailedCheck = 1
						and c.isSQLBox = 1
						and c.isEnabled = 1
					group by a.groupName, b.job_id, jobName
					having count(distinct c.ukey) = 0
				) a

		insert into #commands (commandText, commandNotes)
		select 'EXEC msdb.dbo.sp_update_job ''' + convert(varchar(100), job_id) + ''', @Enabled = 1', 'Enabling SQL Detailed Check for ' + a.groupName
			from (
				select a.groupName, b.job_id, jobName, count(distinct c.ukey) as numServers
					from dm_serverGroups a (nolock)
					join (
						select job_id, [name] as jobName, substring([name], charindex(' - ', [name]) + 3, 100) as groupName
							from msdb..sysjobs (nolock)
							where [name] like '%sql detailed%'
								and enabled = 0
						) b on a.groupName = b.groupName
					left outer join dm_servers c (nolock) on a.ukey = c.ukey_group
						and c.detailedCheck = 1
						and c.isSQLBox = 1
						and c.isEnabled = 1
					group by a.groupName, b.job_id, jobName
					having count(distinct c.ukey) > 0
				) a

		--*******************************************************************************************************************
		-- SQL Fragmentation Check

		insert into #commands (commandText, commandNotes)
		select 'EXEC msdb.dbo.sp_update_job ''' + convert(varchar(100), job_id) + ''', @enabled = 0', 'Disabling SQL Fragmentation Check for ' + a.groupName
			from (
				select a.groupName, b.job_id, jobName, count(distinct c.ukey) as numServers
					from dm_serverGroups a (nolock)
					join (
						select job_id, [name] as jobName, substring([name], charindex(' - ', [name]) + 3, 100) as groupName
							from msdb..sysjobs  (nolock)
							where [name] like '%sql fragmentation%'
								and enabled = 1
						) b on a.groupName = b.groupName
					left outer join dm_servers c (nolock) on a.ukey = c.ukey_group
						and c.fragmentationCheck = 1
						and c.isSQLBox = 1
						and c.isEnabled = 1
					group by a.groupName, b.job_id, jobName
					having count(distinct c.ukey) = 0
				) a

		insert into #commands (commandText, commandNotes)
		select 'EXEC msdb.dbo.sp_update_job ''' + convert(varchar(100), job_id) + ''', @Enabled = 1', 'Enabling SQL Fragmentation Check for ' + a.groupName
			from (
				select a.groupName, b.job_id, jobName, count(distinct c.ukey) as numServers
					from dm_serverGroups a (nolock)
					join (
						select job_id, [name] as jobName, substring([name], charindex(' - ', [name]) + 3, 100) as groupName
							from msdb..sysjobs  (nolock)
							where [name] like '%sql fragmentation%'
								and enabled = 0
						) b on a.groupName = b.groupName
					left outer join dm_servers c (nolock) on a.ukey = c.ukey_group
						and c.fragmentationCheck = 1
						and c.isSQLBox = 1
						and c.isEnabled = 1
					group by a.groupName, b.job_id, jobName
					having count(distinct c.ukey) > 0
				) a

		--*******************************************************************************************************************
		-- SQL Integrity Check

		insert into #commands (commandText, commandNotes)
		select 'EXEC msdb.dbo.sp_update_job ''' + convert(varchar(100), job_id) + ''', @enabled = 0', 'Disabling SQL Integrity Check for ' + a.groupName
			from (
				select a.groupName, b.job_id, jobName, count(distinct c.ukey) as numServers
					from dm_serverGroups a (nolock)
					join (
						select job_id, [name] as jobName, substring([name], charindex(' - ', [name]) + 3, 100) as groupName
							from msdb..sysjobs  (nolock)
							where [name] like '%sql integrity%'
								and enabled = 1
						) b on a.groupName = b.groupName
					left outer join dm_servers c (nolock) on a.ukey = c.ukey_group
						and c.integrityCheck = 1
						and c.isSQLBox = 1
						and c.isEnabled = 1
					group by a.groupName, b.job_id, jobName
					having count(distinct c.ukey) = 0
				) a

		insert into #commands (commandText, commandNotes)
		select 'EXEC msdb.dbo.sp_update_job ''' + convert(varchar(100), job_id) + ''', @Enabled = 1', 'Enabling SQL Integrity Check for ' + a.groupName
			from (
				select a.groupName, b.job_id, jobName, count(distinct c.ukey) as numServers
					from dm_serverGroups a (nolock)
					join (
						select job_id, [name] as jobName, substring([name], charindex(' - ', [name]) + 3, 100) as groupName
							from msdb..sysjobs (nolock)
							where [name] like '%sql integrity%'
								and enabled = 0
						) b on a.groupName = b.groupName
					left outer join dm_servers c (nolock) on a.ukey = c.ukey_group
						and c.integrityCheck = 1
						and c.isSQLBox = 1
						and c.isEnabled = 1
					group by a.groupName, b.job_id, jobName
					having count(distinct c.ukey) > 0
				) a

		--*******************************************************************************************************************
		-- SQL Service Check

		insert into #commands (commandText, commandNotes)
		select 'EXEC msdb.dbo.sp_update_job ''' + convert(varchar(100), job_id) + ''', @enabled = 0', 'Disabling SQL Services Check for ' + a.groupName
			from (
				select a.groupName, b.job_id, jobName, count(distinct c.ukey) as numServers
					from dm_serverGroups a (nolock)
					join (
						select job_id, [name] as jobName, substring([name], charindex(' - ', [name]) + 3, 100) as groupName
							from msdb..sysjobs  (nolock)
							where [name] like '%sql service%'
								and enabled = 1
						) b on a.groupName = b.groupName
					left outer join dm_servers c (nolock) on a.ukey = c.ukey_group
						and c.serviceCheck = 1
						and c.isSQLBox = 1
						and c.isEnabled = 1
					group by a.groupName, b.job_id, jobName
					having count(distinct c.ukey) = 0
				) a

		insert into #commands (commandText, commandNotes)
		select 'EXEC msdb.dbo.sp_update_job ''' + convert(varchar(100), job_id) + ''', @Enabled = 1', 'Enabling SQL Services Check for ' + a.groupName
			from (
				select a.groupName, b.job_id, jobName, count(distinct c.ukey) as numServers
					from dm_serverGroups a (nolock)
					join (
						select job_id, [name] as jobName, substring([name], charindex(' - ', [name]) + 3, 100) as groupName
							from msdb..sysjobs  (nolock)
							where [name] like '%sql service%'
								and enabled = 0
						) b on a.groupName = b.groupName
					left outer join dm_servers c (nolock) on a.ukey = c.ukey_group
						and c.serviceCheck = 1
						and c.isSQLBox = 1
						and c.isEnabled = 1
					group by a.groupName, b.job_id, jobName
					having count(distinct c.ukey) > 0
				) a

		--*******************************************************************************************************************
		-- Configuration Check

		insert into #commands (commandText, commandNotes)
		select 'EXEC msdb.dbo.sp_update_job ''' + convert(varchar(100), job_id) + ''', @enabled = 0', 'Disabling WMI Configuration Check for ' + a.groupName
			from (
				select a.groupName, b.job_id, jobName, count(distinct c.ukey) as numServers
					from dm_serverGroups a (nolock)
					join (
						select job_id, [name] as jobName, substring([name], charindex(' - ', [name]) + 3, 100) as groupName
							from msdb..sysjobs  (nolock)
							where [name] like '%configuration check%'
								and enabled = 1
						) b on a.groupName = b.groupName
					left outer join dm_servers c (nolock) on a.ukey = c.ukey_group
						and c.configurationCheck = 1
						and c.isEnabled = 1
					group by a.groupName, b.job_id, jobName
					having count(distinct c.ukey) = 0
				) a

		insert into #commands (commandText, commandNotes)
		select 'EXEC msdb.dbo.sp_update_job ''' + convert(varchar(100), job_id) + ''', @Enabled = 1', 'Enabling WMI Configuration Check for ' + a.groupName
			from (
				select a.groupName, b.job_id, jobName, count(distinct c.ukey) as numServers
					from dm_serverGroups a (nolock)
					join (
						select job_id, [name] as jobName, substring([name], charindex(' - ', [name]) + 3, 100) as groupName
							from msdb..sysjobs  (nolock)
							where [name] like '%configuration check%'
								and enabled = 0
						) b on a.groupName = b.groupName
					left outer join dm_servers c (nolock) on a.ukey = c.ukey_group
						and c.configurationCheck = 1
						and c.isEnabled = 1
					group by a.groupName, b.job_id, jobName
					having count(distinct c.ukey) > 0
				) a

		--*******************************************************************************************************************
		-- Event Log Check

		insert into #commands (commandText, commandNotes)
		select 'EXEC msdb.dbo.sp_update_job ''' + convert(varchar(100), job_id) + ''', @enabled = 0', 'Disabling Windows Event Log Check for ' + a.groupName
			from (
				select a.groupName, b.job_id, jobName, count(distinct c.ukey) as numServers
					from dm_serverGroups a (nolock)
					join (
						select job_id, [name] as jobName, substring([name], charindex(' - ', [name]) + 3, 100) as groupName
							from msdb..sysjobs  (nolock)
							where [name] like '%eventlog check%'
								and enabled = 1
						) b on a.groupName = b.groupName
					left outer join dm_servers c (nolock) on a.ukey = c.ukey_group
						and c.eventLogCheck = 1
						and c.isEnabled = 1
					group by a.groupName, b.job_id, jobName
					having count(distinct c.ukey) = 0
				) a

		--insert into #commands (commandText, commandNotes)
		--select 'EXEC msdb.dbo.sp_update_job ''' + convert(varchar(100), job_id) + ''', @Enabled = 1', 'Enabling Windows Event Log Check for ' + a.groupName
		--	from (
		--		select a.groupName, b.job_id, jobName, count(distinct c.ukey) as numServers
		--			from dm_serverGroups a (nolock)
		--			join (
		--				select job_id, [name] as jobName, substring([name], charindex(' - ', [name]) + 3, 100) as groupName
		--					from msdb..sysjobs (nolock)
		--					where [name] like '%EventLog Check - All Servers%'
		--						and enabled = 0
		--				) b on a.groupName = b.groupName
		--			left outer join dm_servers c (nolock) on a.ukey = c.ukey_group
		--				and c.eventLogCheck = 1
		--				and c.isEnabled = 1
		--			group by a.groupName, b.job_id, jobName
		--			having count(distinct c.ukey) > 0
		--		) a
	end


	while exists (select top 1 commandText from #commands)
	begin
		select top 1
			@cSQLString = commandText,
			@cCommandNotes = commandNotes
			from #commands

		insert into notificationLog_stage (subject, message, severity, serverName) values (@cCommandNotes, @cCommandNotes, 2, @@servername)

		exec sp_executeSQL @cSQLString

		delete from #commands where commandText = @cSQLString
	end

end
GO
IF OBJECT_ID(N'dbo.trg_serverGroups', N'TR') IS NOT NULL DROP TRIGGER [dbo].[trg_serverGroups]
GO
/****** Object:  Trigger [dbo].[trg_serverGroups]    Script Date: 11/6/2026 9:52:52 AM ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
-- insert into dm_settings (settingValue, settingName) values ('sa', 'Job Owner')

-- update dm_serverGroups set isProduction = isProduction
CREATE trigger [dbo].[trg_serverGroups] on [dbo].[dm_serverGroups] for insert, update, delete
as
begin
	declare @nUkeyGroup int
	declare @cSQLString nvarchar(4000)
	declare @cGroupName varchar(200)
	declare @cJobOwner varchar(200)
	declare @nUkeyJob int
	declare @cStepName varchar(500)
	declare @cJobName varchar(500)
	declare @cStepText varchar(8000)
	declare @cStepDatabase varchar(200)

	declare @jobsToDelete table (ukey_job int)

	set @cJobOwner = (select top 1 settingValue from dm_settings where settingName = 'Job Owner')

	set @cJobOwner = isnull(@cJobOwner, 'sa')

	set @nUkeyGroup = 0

	while exists (select top 1 ukey from deleted where ukey > @nUkeyGroup)
	begin
		select top 1 @nUkeyGroup = ukey, @cGroupName = groupName from deleted where ukey > @nUkeyGroup order by ukey

		if object_id('scheduler.dbo.jobs') is not null	-- the 2010 Scheduler database; SQL Free Agent uses msdb
		begin

			insert into @jobsToDelete (ukey_job)
			select distinct ukey
				from scheduler.dbo.jobs (nolock)
				where jobName = 'PING Check Solo Servers - ' + @cGroupName
					or jobName = 'SQL Detailed Check - ' + @cGroupName
					or jobName = 'SQL Integrity Check - ' + @cGroupName
					or jobName = 'SQL Service Check - ' + @cGroupName
					or jobName = 'SQL Fragmentation Check - ' + @cGroupName
					or jobName = 'Configuration Check - ' + @cGroupName

			set @nUkeyJob = 0

			while exists (select top 1 ukey_job from @jobsToDelete where ukey_job > @nUkeyJob)
			begin
				select top 1
					@nUkeyJob = ukey_job
					from @jobsToDelete
					where ukey_job > @nUkeyJob
					order by ukey_job

				exec scheduler.dbo.pr_job_delete @nUkeyJob
			end

		end
		else
		begin
			set @cSQLString ='
			USE [msdb]

			IF  EXISTS (SELECT job_id FROM msdb.dbo.sysjobs_view WHERE name = N''PING check solo servers - ' + @cGroupName + ''')
				EXEC msdb.dbo.sp_delete_job @job_name=N''PING check solo servers - ' + @cGroupName + ''', @delete_unused_schedule=1

			IF  EXISTS (SELECT job_id FROM msdb.dbo.sysjobs_view WHERE name = N''SQL Detailed Check - ' + @cGroupName + ''')
				EXEC msdb.dbo.sp_delete_job @job_name=N''SQL Detailed Check - ' + @cGroupName + ''', @delete_unused_schedule=1

			IF  EXISTS (SELECT job_id FROM msdb.dbo.sysjobs_view WHERE name = N''SQL Integrity Check - ' + @cGroupName + ''')
				EXEC msdb.dbo.sp_delete_job @job_name=N''SQL Integrity Check - ' + @cGroupName + ''', @delete_unused_schedule=1

			IF  EXISTS (SELECT job_id FROM msdb.dbo.sysjobs_view WHERE name = N''SQL Service Check - ' + @cGroupName + ''')
				EXEC msdb.dbo.sp_delete_job @job_name=N''SQL Service Check - ' + @cGroupName + ''', @delete_unused_schedule=1

			IF  EXISTS (SELECT job_id FROM msdb.dbo.sysjobs_view WHERE name = N''SQL Fragmentation Check - ' + @cGroupName + ''')
				EXEC msdb.dbo.sp_delete_job @job_name=N''SQL Fragmentation Check - ' + @cGroupName + ''', @delete_unused_schedule=1

			IF  EXISTS (SELECT job_id FROM msdb.dbo.sysjobs_view WHERE name = N''Configuration Check - ' + @cGroupName + ''')
				EXEC msdb.dbo.sp_delete_job @job_name=N''Configuration Check - ' + @cGroupName + ''', @delete_unused_schedule=1'

			exec sp_executeSQL @cSQLString
		end
	end

	set @nUkeyGroup = 0

	while exists (select top 1 ukey from inserted where ukey > @nUkeyGroup)
	begin
		select top 1 @nUkeyGroup = ukey, @cGroupName = groupName from inserted where ukey > @nUkeyGroup order by ukey

		if exists (select top 1 [name] from master.dbo.sysdatabases where [name] = 'Configuration')
		begin

			if object_id('scheduler.dbo.jobs') is not null	-- the 2010 Scheduler database; SQL Free Agent uses msdb
			begin

				set @cStepDatabase = 'Configuration'
				set @cJobName = 'Configuration Check - ' + @cGroupName
				exec scheduler.dbo.pr_addJob @cJobName, @nUkeyJob out

				set @cStepName = 'pr_readWMIObjects'
				set @cStepText = 'exec pr_readWMIObjects ' + convert(varchar(10), @nUkeyGroup)
				exec scheduler.dbo.pr_addJobStep @nUkeyJob, @cStepName, @cStepDatabase, @cStepText, 1, 0, 0, 0

				set @cStepName = 'pr_processStagedData'
				set @cStepText = 'exec pr_processStagedData ' + convert(varchar(10), @nUkeyGroup)
				exec scheduler.dbo.pr_addJobStep @nUkeyJob, @cStepName, @cStepDatabase, @cStepText, 2, 0, 0, 0

				set @cStepName = 'pr_processRunResults'
				set @cStepText = 'exec pr_processRunResults ' + convert(varchar(10), @nUkeyGroup)
				exec scheduler.dbo.pr_addJobStep @nUkeyJob, @cStepName, @cStepDatabase, @cStepText, 3, 0, 0, 0

				exec scheduler.dbo.pr_addJobSchedule @nUkeyJob, 0, 0, 10
				exec scheduler.dbo.pr_job_start @nUkeyJob

			end
			else
			begin

				-- create the configuration check job
				set @cSQLString ='
USE [msdb]

DECLARE @ReturnCode INT
DECLARE @jobId BINARY(16)

set @ReturnCode = 0

begin transaction

IF  EXISTS (SELECT job_id FROM msdb.dbo.sysjobs_view WHERE name = N''Configuration Check - ' + @cGroupName + ''')
	EXEC msdb.dbo.sp_delete_job @job_name=N''Configuration Check - ' + @cGroupName + ''', @delete_unused_schedule=1

IF NOT EXISTS (SELECT name FROM msdb.dbo.syscategories WHERE name=N''SQLBeat'' AND category_class=1)
BEGIN
	EXEC @ReturnCode = msdb.dbo.sp_add_category @class=N''JOB'', @type=N''LOCAL'', @name=N''SQLBeat''
	IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
END

EXEC @ReturnCode =  msdb.dbo.sp_add_job @job_name=N''Configuration Check - ' + @cGroupName + ''',
		@enabled=1,
		@notify_level_eventlog=2,
		@notify_level_email=0,
		@notify_level_netsend=0,
		@notify_level_page=0,
		@delete_level=0,
		@description=N''Run a configuration check of each server in this group and record the results.'',
		@category_name=N''SQLBeat'',
		@owner_login_name=N''' + @cJobOwner + ''', @job_id = @jobId OUTPUT
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback


EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_id=@jobId, @step_name=N''pr_readWMIObjects'',
		@step_id=1,
		@cmdexec_success_code=0,
		@on_success_action=3,
		@on_success_step_id=0,
		@on_fail_action=2,
		@on_fail_step_id=0,
		@retry_attempts=0,
		@retry_interval=0,
		@os_run_priority=0, @subsystem=N''TSQL'',
		@command=N''pr_readWMIObjects ' + convert(varchar(10), @nUkeyGroup) + ''',
		@database_name=N''Configuration'',
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0)
	GOTO QuitWithRollback
EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_id=@jobId, @step_name=N''pr_processStagedData'',
		@step_id=2,
		@cmdexec_success_code=0,
		@on_success_action=3,
		@on_success_step_id=0,
		@on_fail_action=2,
		@on_fail_step_id=0,
		@retry_attempts=0,
		@retry_interval=0,
		@os_run_priority=0, @subsystem=N''TSQL'',
		@command=N''pr_processStagedData ' + convert(varchar(10), @nUkeyGroup) + ''',
		@database_name=N''Configuration'',
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0)
	GOTO QuitWithRollback
EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_id=@jobId, @step_name=N''pr_processRunResults'',
		@step_id=3,
		@cmdexec_success_code=0,
		@on_success_action=3,
		@on_success_step_id=0,
		@on_fail_action=2,
		@on_fail_step_id=0,
		@retry_attempts=0,
		@retry_interval=0,
		@os_run_priority=0, @subsystem=N''TSQL'',
		@command=N''pr_processRunResults ' + convert(varchar(10), @nUkeyGroup) + ''',
		@database_name=N''Configuration'',
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0)
	GOTO QuitWithRollback
EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_id=@jobId, @step_name=N''pr_disableFailingCounters'',
		@step_id=4,
		@cmdexec_success_code=0,
		@on_success_action=1,
		@on_success_step_id=0,
		@on_fail_action=2,
		@on_fail_step_id=0,
		@retry_attempts=0,
		@retry_interval=0,
		@os_run_priority=0, @subsystem=N''TSQL'',
		@command=N''pr_disableFailingCounters ' + convert(varchar(10), @nUkeyGroup) + ''',
		@database_name=N''Configuration'',
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0)
	GOTO QuitWithRollback
EXEC @ReturnCode = msdb.dbo.sp_update_job @job_id = @jobId, @start_step_id = 1
IF (@@ERROR <> 0 OR @ReturnCode <> 0)
	GOTO QuitWithRollback
EXEC @ReturnCode = msdb.dbo.sp_add_jobschedule @job_id=@jobId, @name=N''Every 10 minutes'',
		@enabled=1,
		@freq_type=4,
		@freq_interval=1,
		@freq_subday_type=4,
		@freq_subday_interval=1,
		@freq_relative_interval=0,
		@freq_recurrence_factor=0,
		@active_start_date=20070927,
		@active_end_date=99991231,
		@active_start_time=100,
		@active_end_time=235959
IF (@@ERROR <> 0 OR @ReturnCode <> 0)
	GOTO QuitWithRollback

EXEC @ReturnCode = msdb.dbo.sp_add_jobserver @job_id = @jobId, @server_name = N''(local)''
IF (@@ERROR <> 0 OR @ReturnCode <> 0)
	GOTO QuitWithRollback
COMMIT TRANSACTION
GOTO EndSave
QuitWithRollback:
    IF (@@TRANCOUNT > 0) ROLLBACK TRANSACTION
EndSave:'

				exec sp_executeSQL @cSQLString

			end

		end

		--***************************************************************************************************************
		--***************************************************************************************************************
		-- create the PING checking job

		if object_id('scheduler.dbo.jobs') is not null	-- the 2010 Scheduler database; SQL Free Agent uses msdb
		begin

			set @cStepDatabase = 'Notification'
			set @cJobName = 'PING check solo servers - ' + @cGroupName
			exec scheduler.dbo.pr_addJob @cJobName, @nUkeyJob out

			set @cStepName = 'pr_pingSoloServers'
			set @cStepText = 'exec pr_pingSoloServers ' + convert(varchar(10), @nUkeyGroup)
			exec scheduler.dbo.pr_addJobStep @nUkeyJob, @cStepName, @cStepDatabase, @cStepText, 1, 0, 0, 0

			exec scheduler.dbo.pr_addJobSchedule @nUkeyJob, 0, 0, 1
			exec scheduler.dbo.pr_job_start @nUkeyJob

		end
		else
		begin

			set @cSQLString ='
USE [msdb]

DECLARE @ReturnCode INT
DECLARE @jobId BINARY(16)

set @ReturnCode = 0

begin transaction

IF  EXISTS (SELECT job_id FROM msdb.dbo.sysjobs_view WHERE name = N''PING check solo servers - ' + @cGroupName + ''')
	EXEC msdb.dbo.sp_delete_job @job_name=N''PING check solo servers - ' + @cGroupName + ''', @delete_unused_schedule=1

IF NOT EXISTS (SELECT name FROM msdb.dbo.syscategories WHERE name=N''SQLBeat'' AND category_class=1)
BEGIN
	EXEC @ReturnCode = msdb.dbo.sp_add_category @class=N''JOB'', @type=N''LOCAL'', @name=N''SQLBeat''
	IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
END

EXEC @ReturnCode =  msdb.dbo.sp_add_job @job_name=N''PING check solo servers - ' + @cGroupName + ''',
		@enabled=1,
		@notify_level_eventlog=2,
		@notify_level_email=0,
		@notify_level_netsend=0,
		@notify_level_page=0,
		@delete_level=0,
		@description=N''Issue a PING against each server in this group and record the results.'',
		@category_name=N''SQLBeat'',
		@owner_login_name=N''' + @cJobOwner + ''', @job_id = @jobId OUTPUT
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback

EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_id=@jobId, @step_name=N''pr_pingSoloServers'',
		@step_id=1,
		@cmdexec_success_code=0,
		@on_success_action=1,
		@on_success_step_id=0,
		@on_fail_action=2,
		@on_fail_step_id=0,
		@retry_attempts=0,
		@retry_interval=1,
		@os_run_priority=0, @subsystem=N''TSQL'',
		@command=N''exec pr_pingSoloServers ' + convert(varchar(10), @nUkeyGroup) + ''',
		@database_name=N''Notification'',
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0)
	GOTO QuitWithRollback
EXEC @ReturnCode = msdb.dbo.sp_update_job @job_id = @jobId, @start_step_id = 1
IF (@@ERROR <> 0 OR @ReturnCode <> 0)
	GOTO QuitWithRollback
EXEC @ReturnCode = msdb.dbo.sp_add_jobschedule @job_id=@jobId, @name=N''Every minute'',
		@enabled=1,
		@freq_type=4,
		@freq_interval=1,
		@freq_subday_type=4,
		@freq_subday_interval=1,
		@freq_relative_interval=0,
		@freq_recurrence_factor=0,
		@active_start_date=20070917,
		@active_end_date=99991231,
		@active_start_time=0,
		@active_end_time=235959
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback

EXEC @ReturnCode = msdb.dbo.sp_add_jobserver @job_id = @jobId, @server_name = N''(local)''
IF (@@ERROR <> 0 OR @ReturnCode <> 0)
	GOTO QuitWithRollback
COMMIT TRANSACTION
GOTO EndSave
QuitWithRollback:
    IF (@@TRANCOUNT > 0) ROLLBACK TRANSACTION
EndSave:'

			exec sp_executeSQL @cSQLString
		end

		--***************************************************************************************************************
		--***************************************************************************************************************
		-- create the detailed check job

		if object_id('scheduler.dbo.jobs') is not null	-- the 2010 Scheduler database; SQL Free Agent uses msdb
		begin

			set @cStepDatabase = 'Notification'
			set @cJobName = 'SQL Detailed Check - ' + @cGroupName
			exec scheduler.dbo.pr_addJob @cJobName, @nUkeyJob out

			set @cStepName = 'pr_examineAllServers'
			set @cStepText = 'exec pr_examineAllServers ' + convert(varchar(10), @nUkeyGroup)
			exec scheduler.dbo.pr_addJobStep @nUkeyJob, @cStepName, @cStepDatabase, @cStepText, 1, 0, 0, 0

			exec scheduler.dbo.pr_addJobSchedule @nUkeyJob, 0, 0, 1
			exec scheduler.dbo.pr_job_start @nUkeyJob

		end
		else
		begin
			set @cSQLString ='
USE [msdb]

DECLARE @ReturnCode INT
DECLARE @jobId BINARY(16)

set @ReturnCode = 0

begin transaction

IF  EXISTS (SELECT job_id FROM msdb.dbo.sysjobs_view WHERE name = N''SQL Detailed Check - ' + @cGroupName + ''')
	EXEC msdb.dbo.sp_delete_job @job_name=N''SQL Detailed Check - ' + @cGroupName + ''', @delete_unused_schedule=1

IF NOT EXISTS (SELECT name FROM msdb.dbo.syscategories WHERE name=N''SQLBeat'' AND category_class=1)
BEGIN
	EXEC @ReturnCode = msdb.dbo.sp_add_category @class=N''JOB'', @type=N''LOCAL'', @name=N''SQLBeat''
	IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
END

EXEC @ReturnCode =  msdb.dbo.sp_add_job @job_name=N''SQL Detailed Check - ' + @cGroupName + ''',
		@enabled=1,
		@notify_level_eventlog=2,
		@notify_level_email=0,
		@notify_level_netsend=0,
		@notify_level_page=0,
		@delete_level=0,
		@description=N''Run a detailed SQL check against each server in this group and record the results.'',
		@category_name=N''SQLBeat'',
		@owner_login_name=N''' + @cJobOwner + ''', @job_id = @jobId OUTPUT
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback

EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_id=@jobId, @step_name=N''pr_examineAllServers'',
		@step_id=1,
		@cmdexec_success_code=0,
		@on_success_action=1,
		@on_success_step_id=0,
		@on_fail_action=2,
		@on_fail_step_id=0,
		@retry_attempts=0,
		@retry_interval=1,
		@os_run_priority=0, @subsystem=N''TSQL'',
		@command=N''exec pr_examineAllServers ' + convert(varchar(10), @nUkeyGroup) + ''',
		@database_name=N''Notification'',
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0)
	GOTO QuitWithRollback
EXEC @ReturnCode = msdb.dbo.sp_update_job @job_id = @jobId, @start_step_id = 1
IF (@@ERROR <> 0 OR @ReturnCode <> 0)
	GOTO QuitWithRollback
EXEC @ReturnCode = msdb.dbo.sp_add_jobschedule @job_id=@jobId, @name=N''Every minute'',
		@enabled=1,
		@freq_type=4,
		@freq_interval=1,
		@freq_subday_type=4,
		@freq_subday_interval=1,
		@freq_relative_interval=0,
		@freq_recurrence_factor=0,
		@active_start_date=20070917,
		@active_end_date=99991231,
		@active_start_time=0,
		@active_end_time=235959
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback

EXEC @ReturnCode = msdb.dbo.sp_add_jobserver @job_id = @jobId, @server_name = N''(local)''
IF (@@ERROR <> 0 OR @ReturnCode <> 0)
	GOTO QuitWithRollback
COMMIT TRANSACTION
GOTO EndSave
QuitWithRollback:
    IF (@@TRANCOUNT > 0) ROLLBACK TRANSACTION
EndSave:'

			exec sp_executeSQL @cSQLString
		end

		--***************************************************************************************************************
		--***************************************************************************************************************
		-- create the integrity check job
		if object_id('scheduler.dbo.jobs') is not null	-- the 2010 Scheduler database; SQL Free Agent uses msdb
		begin

			set @cStepDatabase = 'Notification'
			set @cJobName = 'SQL Integrity Check - ' + @cGroupName
			exec scheduler.dbo.pr_addJob @cJobName, @nUkeyJob out

			set @cStepName = 'pr_checkIntegrity'
			set @cStepText = 'exec pr_checkIntegrity ' + convert(varchar(10), @nUkeyGroup)
			exec scheduler.dbo.pr_addJobStep @nUkeyJob, @cStepName, @cStepDatabase, @cStepText, 1, 0, 0, 0

			exec scheduler.dbo.pr_addJobSchedule @nUkeyJob, 0, 0, 60
			exec scheduler.dbo.pr_job_start @nUkeyJob

		end
		else
		begin
			set @cSQLString ='
USE [msdb]

DECLARE @ReturnCode INT
DECLARE @jobId BINARY(16)

set @ReturnCode = 0

begin transaction

IF  EXISTS (SELECT job_id FROM msdb.dbo.sysjobs_view WHERE name = N''SQL Integrity Check - ' + @cGroupName + ''')
	EXEC msdb.dbo.sp_delete_job @job_name=N''SQL Integrity Check - ' + @cGroupName + ''', @delete_unused_schedule=1

IF NOT EXISTS (SELECT name FROM msdb.dbo.syscategories WHERE name=N''SQLBeat'' AND category_class=1)
BEGIN
	EXEC @ReturnCode = msdb.dbo.sp_add_category @class=N''JOB'', @type=N''LOCAL'', @name=N''SQLBeat''
	IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
END

EXEC @ReturnCode =  msdb.dbo.sp_add_job @job_name=N''SQL Integrity Check - ' + @cGroupName + ''',
		@enabled=1,
		@notify_level_eventlog=2,
		@notify_level_email=0,
		@notify_level_netsend=0,
		@notify_level_page=0,
		@delete_level=0,
		@description=N''Run an integrity check of all databases against each server in this group and record the results.'',
		@category_name=N''SQLBeat'',
		@owner_login_name=N''' + @cJobOwner + ''', @job_id = @jobId OUTPUT
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback

EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_id=@jobId, @step_name=N''pr_checkIntegrity'',
		@step_id=1,
		@cmdexec_success_code=0,
		@on_success_action=1,
		@on_success_step_id=0,
		@on_fail_action=2,
		@on_fail_step_id=0,
		@retry_attempts=0,
		@retry_interval=1,
		@os_run_priority=0, @subsystem=N''TSQL'',
		@command=N''exec pr_checkIntegrity ' + convert(varchar(10), @nUkeyGroup) + ''',
		@database_name=N''Notification'',
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0)
	GOTO QuitWithRollback
EXEC @ReturnCode = msdb.dbo.sp_update_job @job_id = @jobId, @start_step_id = 1
IF (@@ERROR <> 0 OR @ReturnCode <> 0)
	GOTO QuitWithRollback
EXEC @ReturnCode = msdb.dbo.sp_add_jobschedule @job_id=@jobId, @name=N''Every minute'',
		@enabled=1,
		@freq_type=4,
		@freq_interval=1,
		@freq_subday_type=4,
		@freq_subday_interval=1,
		@freq_relative_interval=0,
		@freq_recurrence_factor=0,
		@active_start_date=20070917,
		@active_end_date=99991231,
		@active_start_time=0,
		@active_end_time=235959
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback

EXEC @ReturnCode = msdb.dbo.sp_add_jobserver @job_id = @jobId, @server_name = N''(local)''
IF (@@ERROR <> 0 OR @ReturnCode <> 0)
	GOTO QuitWithRollback
COMMIT TRANSACTION
GOTO EndSave
QuitWithRollback:
    IF (@@TRANCOUNT > 0) ROLLBACK TRANSACTION
EndSave:'

			exec sp_executeSQL @cSQLString
		end

		--***************************************************************************************************************
		--***************************************************************************************************************
		-- create the service check job
		if object_id('scheduler.dbo.jobs') is not null	-- the 2010 Scheduler database; SQL Free Agent uses msdb
		begin

			set @cStepDatabase = 'Notification'
			set @cJobName = 'SQL Service Check - ' + @cGroupName
			exec scheduler.dbo.pr_addJob @cJobName, @nUkeyJob out

			set @cStepName = 'pr_checkServices'
			set @cStepText = 'exec pr_checkServices ' + convert(varchar(10), @nUkeyGroup)
			exec scheduler.dbo.pr_addJobStep @nUkeyJob, @cStepName, @cStepDatabase, @cStepText, 1, 0, 0, 0

			exec scheduler.dbo.pr_addJobSchedule @nUkeyJob, 0, 0, 5
			exec scheduler.dbo.pr_job_start @nUkeyJob

		end
		else
		begin
			set @cSQLString ='
USE [msdb]

DECLARE @ReturnCode INT
DECLARE @jobId BINARY(16)

set @ReturnCode = 0

begin transaction

IF  EXISTS (SELECT job_id FROM msdb.dbo.sysjobs_view WHERE name = N''SQL Service Check - ' + @cGroupName + ''')
	EXEC msdb.dbo.sp_delete_job @job_name=N''SQL Service Check - ' + @cGroupName + ''', @delete_unused_schedule=1

IF NOT EXISTS (SELECT name FROM msdb.dbo.syscategories WHERE name=N''SQLBeat'' AND category_class=1)
BEGIN
	EXEC @ReturnCode = msdb.dbo.sp_add_category @class=N''JOB'', @type=N''LOCAL'', @name=N''SQLBeat''
	IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
END

EXEC @ReturnCode =  msdb.dbo.sp_add_job @job_name=N''SQL Service Check - ' + @cGroupName + ''',
		@enabled=1,
		@notify_level_eventlog=2,
		@notify_level_email=0,
		@notify_level_netsend=0,
		@notify_level_page=0,
		@delete_level=0,
		@description=N''Run an service check of each server in this group and record the results.'',
		@category_name=N''SQLBeat'',
		@owner_login_name=N''' + @cJobOwner + ''', @job_id = @jobId OUTPUT
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback

EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_id=@jobId, @step_name=N''pr_checkServices'',
		@step_id=1,
		@cmdexec_success_code=0,
		@on_success_action=1,
		@on_success_step_id=0,
		@on_fail_action=2,
		@on_fail_step_id=0,
		@retry_attempts=0,
		@retry_interval=1,
		@os_run_priority=0, @subsystem=N''TSQL'',
		@command=N''exec pr_checkServices ' + convert(varchar(10), @nUkeyGroup) + ''',
		@database_name=N''Notification'',
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0)
	GOTO QuitWithRollback
EXEC @ReturnCode = msdb.dbo.sp_update_job @job_id = @jobId, @start_step_id = 1
IF (@@ERROR <> 0 OR @ReturnCode <> 0)
	GOTO QuitWithRollback
EXEC @ReturnCode = msdb.dbo.sp_add_jobschedule @job_id=@jobId, @name=N''Every minute'',
		@enabled=1,
		@freq_type=4,
		@freq_interval=1,
		@freq_subday_type=4,
		@freq_subday_interval=1,
		@freq_relative_interval=0,
		@freq_recurrence_factor=0,
		@active_start_date=20070917,
		@active_end_date=99991231,
		@active_start_time=0,
		@active_end_time=235959
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback

EXEC @ReturnCode = msdb.dbo.sp_add_jobserver @job_id = @jobId, @server_name = N''(local)''
IF (@@ERROR <> 0 OR @ReturnCode <> 0)
	GOTO QuitWithRollback
COMMIT TRANSACTION
GOTO EndSave
QuitWithRollback:
    IF (@@TRANCOUNT > 0) ROLLBACK TRANSACTION
EndSave:'

			exec sp_executeSQL @cSQLString
		end

		--***************************************************************************************************************
		--***************************************************************************************************************

		-- create the fragmentation check job
		if object_id('scheduler.dbo.jobs') is not null	-- the 2010 Scheduler database; SQL Free Agent uses msdb
		begin

			set @cStepDatabase = 'Notification'
			set @cJobName = 'SQL Fragmentation Check - ' + @cGroupName
			exec scheduler.dbo.pr_addJob @cJobName, @nUkeyJob out

			set @cStepName = 'pr_checkFragmentation'
			set @cStepText = 'exec pr_checkFragmentation ' + convert(varchar(10), @nUkeyGroup)
			exec scheduler.dbo.pr_addJobStep @nUkeyJob, @cStepName, @cStepDatabase, @cStepText, 1, 0, 0, 0

			exec scheduler.dbo.pr_addJobSchedule @nUkeyJob, 0, 0, 60
			exec scheduler.dbo.pr_job_start @nUkeyJob

		end
		else
		begin
			set @cSQLString ='
USE [msdb]

DECLARE @ReturnCode INT
DECLARE @jobId BINARY(16)

set @ReturnCode = 0

begin transaction

IF  EXISTS (SELECT job_id FROM msdb.dbo.sysjobs_view WHERE name = N''SQL Fragmentation Check - ' + @cGroupName + ''')
	EXEC msdb.dbo.sp_delete_job @job_name=N''SQL Fragmentation Check - ' + @cGroupName + ''', @delete_unused_schedule=1

IF NOT EXISTS (SELECT name FROM msdb.dbo.syscategories WHERE name=N''SQLBeat'' AND category_class=1)
BEGIN
	EXEC @ReturnCode = msdb.dbo.sp_add_category @class=N''JOB'', @type=N''LOCAL'', @name=N''SQLBeat''
	IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
END

EXEC @ReturnCode =  msdb.dbo.sp_add_job @job_name=N''SQL Fragmentation Check - ' + @cGroupName + ''',
		@enabled=1,
		@notify_level_eventlog=2,
		@notify_level_email=0,
		@notify_level_netsend=0,
		@notify_level_page=0,
		@delete_level=0,
		@description=N''Run a fragmentation check of all databases against each server in this group and record the results.'',
		@category_name=N''SQLBeat'',
		@owner_login_name=N''' + @cJobOwner + ''', @job_id = @jobId OUTPUT
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback

EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_id=@jobId, @step_name=N''pr_checkFragmentation'',
		@step_id=1,
		@cmdexec_success_code=0,
		@on_success_action=1,
		@on_success_step_id=0,
		@on_fail_action=2,
		@on_fail_step_id=0,
		@retry_attempts=0,
		@retry_interval=1,
		@os_run_priority=0, @subsystem=N''TSQL'',
		@command=N''exec pr_checkFragmentation ' + convert(varchar(10), @nUkeyGroup) + ''',
		@database_name=N''Notification'',
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0)
	GOTO QuitWithRollback
EXEC @ReturnCode = msdb.dbo.sp_update_job @job_id = @jobId, @start_step_id = 1
IF (@@ERROR <> 0 OR @ReturnCode <> 0)
	GOTO QuitWithRollback
EXEC @ReturnCode = msdb.dbo.sp_add_jobschedule @job_id=@jobId, @name=N''Every minute'',
		@enabled=1,
		@freq_type=4,
		@freq_interval=1,
		@freq_subday_type=4,
		@freq_subday_interval=1,
		@freq_relative_interval=0,
		@freq_recurrence_factor=0,
		@active_start_date=20070917,
		@active_end_date=99991231,
		@active_start_time=0,
		@active_end_time=235959
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback

EXEC @ReturnCode = msdb.dbo.sp_add_jobserver @job_id = @jobId, @server_name = N''(local)''
IF (@@ERROR <> 0 OR @ReturnCode <> 0)
	GOTO QuitWithRollback
COMMIT TRANSACTION
GOTO EndSave
QuitWithRollback:
    IF (@@TRANCOUNT > 0) ROLLBACK TRANSACTION
EndSave:'

			exec sp_executeSQL @cSQLString
		end


	end
end
GO
PRINT 'SQLBeat now supports SQL Server Express with SQL Free Agent.'
GO
