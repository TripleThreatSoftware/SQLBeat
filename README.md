# SQLBeat

Agentless, source-available monitoring and SIEM for Microsoft SQL Server, built entirely
in SQL Server: tables, stored procedures, functions, triggers and SQL Agent jobs.
A product of TTS LLC. https://www.sqlbeat.com

> **Status:** private while the code is prepared for release. The installer is new and not yet tested end to end.

## Layout

| Path | What it holds |
|---|---|
| `databases/Audit/` | Change management and auditing: object changes, rights, AD users and computers, files |
| `databases/Configuration/` | Windows/WMI monitoring: counters, processes, IIS and config file snapshots |
| `databases/Notification/` | The core: server inventory, SQL monitoring, alert rules engine, message staging, settings |
| `databases/Weblogs/` | IIS/Apache weblog import, web farm and URL monitoring |
| `jobs/` | The base SQL Agent jobs. Further jobs are created automatically (see below). |
| `shared/` | Scripts SQLBeat runs against monitored servers (`.sql` via OSQL/sqlcmd, `.ps1` for WMI, event logs, AD) |
| `install/` | `Install-SQLBeat.ps1` for new installations; `upgrades/` holds scripts that bring an existing installation up to date |

Each database folder has `database.sql` plus one file per object under `tables/`,
`procedures/`, `functions/`, `views/`, `triggers/` and `assemblies/`.
Indexes, defaults and constraints live in their table's file. Documented tables carry a
description header and per-column notes; documented procedures carry a description header.

Configuration, Notification and Weblogs create monthly child databases automatically
(for example `Weblogs202610` for October 2026). Those are not scripted here.

## History

The history goes back to June 2008 and was rebuilt from the daily change file:
one commit per day, dated to that day. Each object's file shows its full history
(`git log --follow databases/Notification/procedures/dbo.pr_examineServer.sql`).
One-off scripts from those days (data fixes, tests, setup) are under `history/` in the
commits where they were run, and are removed in the latest snapshot commit.
That commit is a full script-out of the running system on 2026-11-06,
which includes the 2025 object renames.

Throughout the history, passwords are replaced with `REDACTED`, and customer names,
customer server names, domains and people are replaced with generic names
(`AppDb`, `sqldb39`, `example.com`). Customer application code that had been kept
alongside SQLBeat is left out.

## Installing

- **SQL Server Standard edition or above:** run `install/Install-SQLBeat.ps1` from an elevated PowerShell prompt
  (Windows PowerShell 5.1 or PowerShell 7).
  Jobs run on the built-in SQL Server Agent. `Get-Help .\install\Install-SQLBeat.ps1 -Full` lists every option;
  add `-WhatIf` to see what it would do. Full guide: https://www.sqlbeat.com/install.html
- **SQL Server Express:** Express has no SQL Server Agent, so SQLBeat's jobs run on
  [SQL Free Agent](https://www.sqlfreeagent.com), which runs msdb's jobs from inside SQL Server.
  Install SQL Free Agent first, then run the same installer; it sees the Express edition and
  uses SQL Free Agent (`-JobAgent FreeAgent`; the default, `-JobAgent Auto`, chooses for you).
  To run a job by hand, use `exec Scheduler.dbo.sp_start_job N'<job name>'`; msdb's own
  `sp_start_job` needs SQL Server Agent. Express limits each database to 10 GB, so watch the
  Weblogs databases on busy sites.

```powershell
.\install\Install-SQLBeat.ps1 -SqlInstance SQLBEAT01 -SharedFolder D:\SQLBeat\Shared `
    -SharedFolderUnc \\SQLBEAT01\SQLBeatShared -CreateShare `
    -AlertEmail dba@example.com -SmtpServer smtp.example.com `
    -FirstServer SQLPROD01 -FirstServerType 'SQL Server'
```

On SQL Server Express:

```powershell
git clone https://github.com/TripleThreatSoftware/SQLFreeAgent.git
sqlcmd -S .\SQLEXPRESS -E -i SQLFreeAgent\install\Scheduler.sql
.\install\Install-SQLBeat.ps1 -SqlInstance .\SQLEXPRESS -SharedFolder D:\SQLBeat\Shared -CreateShare `
    -AlertEmail dba@example.com -SmtpServer smtp.example.com
```

SQLBeat also monitors Express servers that run SQL Free Agent: it reads their running jobs from
`Scheduler.dbo.pr_enumJobs` instead of SQL Server Agent's `xp_sqlagent_enum_jobs`.

### What the installer does (from the legacy installer's steps)

The old Inno Setup installer also installed SQL Server Express and an ASP.NET control panel;
neither is part of SQLBeat any more. The rest of its steps still apply:

1. **SQL Server instance** dedicated to SQLBeat, SQL authentication enabled, TCP and named pipes on,
   default collation.
2. **Prerequisites:** none beyond Windows PowerShell, which SQLBeat's checks call. (The old installer also added
   PowerShell 7, the Visual C++ runtime and the OLE DB driver for the SQL Express install and dashboards.)
3. **Server options:** enable `xp_cmdshell`, `Agent XPs` (SQL Server Agent only) and `Ole Automation Procedures`.
4. **Create the databases** Audit, Configuration, Notification and Weblogs and their objects.
5. **Settings** in `Notification..dm_settings`: job owner, machine name, SMTP server/port/credentials/SSL,
   default from/to email, shared folder path, partition data and log paths, thresholds.
6. **Monitoring credentials:** SQLBeat reaches monitored servers as its SQL Server service account,
   or with per-server SQL and WMI credentials stored in `dm_servers`.
7. **Shared folder** on the SQLBeat server, holding `shared/`, readable by the service accounts of
   the monitored servers; record its UNC and local paths in `dm_settings`.
8. **Base jobs** from `jobs/`.
9. **Server group:** create at least one row in `Notification..dm_serverGroups`. Its trigger
   (`trg_serverGroups`) creates the per-group monitoring jobs
   (`update dm_serverGroups set isProduction = isProduction` re-runs it).
10. **First alert recipient and rule:** a row in `userEmails` and one in `messageRules`.
11. **First monitored server:** add it to `dm_servers` with its credentials and group, then confirm data
    is arriving and alert email is delivered.

## Bot detection

The Weblogs reports count people separately from bots. Whether traffic is human is decided two
ways, and kept current by the **Monitor - Weblogs - Bot Detection** job (daily, 3:40am):

- **By user agent.** `dm_userAgent.isHuman` comes from the rules in `dm_userAgentRule`: named
  search, AI, social, SEO and monitoring bots, HTTP libraries, headless browsers, scanners,
  browsers years out of date, and non-browser clients. Every user agent is revisited daily
  (`pr_userAgents_reclassify`), so a new rule also catches old traffic. Add your own rules with
  `isSeed = 0`; a `human` rule overrides everything else.
- **By address.** `dm_clientIP.isBlocked` marks addresses whose traffic is not human. Each
  address is classified by network (`pr_clientIP_classify`) using the lists in
  `dm_ipListSource`, downloaded daily: the published crawler ranges of Google, Bing, Apple,
  DuckDuckGo, OpenAI, Anthropic, Perplexity and Common Crawl; iCloud Private Relay; AWS, Google
  Cloud, Azure, Oracle, DigitalOcean and Linode; and the free IPtoASN database for everything
  else. Datacenter addresses are not human. Addresses caught misbehaving
  (`pr_maintainIPBlockList`, every few minutes from **Monitor - Malicious activity**), including
  anything claiming to be a verified bot from outside its operator's list, requests carrying
  attack code or traversal in the URL, repeated URLs rejected by HTTP.sys, and errors on four or
  more of your sites within 30 minutes (a site scan), are blocked; verified
  bots never are, and the block list isn't changed at all while any of their lists is missing; residential and mobile ones are unblocked after 30 clean
  days, because those addresses pass to new people.

Downloads run `shared/Get-IPList.ps1` through `xp_cmdshell`, so the SQL Server needs outbound
HTTPS. Settings are in `Notification..dm_settings` under `Bot Detection - ...`; add your own
addresses to the allow list with `exec Weblogs..pr_ipList_addManual 'Allow list', '203.0.113.10'`.
Existing installations: run `install/upgrades/2026-12-16 Bot detection.sql`.

To see what a run would change before it changes anything, preview the user agent step:
`exec Weblogs..pr_userAgents_reclassify @bPreview = 1` lists the user agents that would become
malicious or bots, with the rule behind each.

The block list keeps a history: `Notification..maliciousIPs` holds every address ever caught, with
`isMalicious = 1` for the ones blocked now, and `maliciousIPReasons` the evidence behind each. Every
change to the list makes a firewall reload its rules, so new attackers are blocked on any run but
addresses are unblocked only from 9:01 to 9:15am, once clean and caught only once. Feed your firewall
`select ipAddress from Notification..maliciousIPs where isMalicious = 1`. Existing installations:
run `install/upgrades/2026-12-20 IP block list history.sql`.

## License

Free to use and modify, for any purpose, under the Apache License 2.0 with the Commons Clause
condition: you may not sell SQLBeat, or a product or service (including hosting or paid support) whose value
derives substantially from it. See [LICENSE.md](LICENSE.md).

## Help

Questions go in [Discussions](https://github.com/TripleThreatSoftware/SQLBeat/discussions). Paid support from TTS is at
[support.triplethreatsoftware.com](https://support.triplethreatsoftware.com/); see [SUPPORT.md](SUPPORT.md).
