-- ================================================================================================
-- Weblogs.dbo.dm_ipListSource
--
-- The published IP lists SQLBeat downloads to tell verified bots, privacy relays and datacenter
-- networks apart from people. One row per list. pr_ipLists_refresh fetches each list with
-- Get-IPList.ps1 (in the shared folder) every refreshHours, and keeps its CIDR ranges in
-- dm_ipListRange. Lists with format 'manual' are maintained by hand with pr_ipList_addManual.
--
--   category    search, ai, fetcher, monitoring  = verified bots: never blocked, and a user agent
--                                                  claiming to be one of them from any other
--                                                  address is treated as an impersonator
--               privacy-relay                    = many people behind shared addresses (iCloud
--                                                  Private Relay); treated like residential
--               datacenter                       = cloud and hosting networks; not human
--               private, allow                   = internal ranges and your own allow list
--               asn                              = the IP-to-ASN database behind dm_asnRange
--   listFamily  the operator, matched against dm_userAgentRule.claimsFamily (Google, Bing...)
--   matchOrder  when an address is on several lists, the lowest matchOrder wins
--   format      cidr (any text, JSON or CSV holding CIDRs or addresses), azure (Microsoft's
--               weekly Service Tags file, filtered to the tag in listFilter), iptoasn, manual
-- ================================================================================================
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
IF OBJECT_ID(N'dbo.dm_ipListSource', N'U') IS NULL
BEGIN
	CREATE TABLE [dbo].[dm_ipListSource](
		[ukey] [int] IDENTITY(1,1) NOT NULL CONSTRAINT [pk_dm_ipListSource] PRIMARY KEY CLUSTERED,
		[listName] [varchar](100) NOT NULL,
		[category] [varchar](30) NOT NULL,
		[listFamily] [varchar](50) NULL,
		[url] [varchar](1000) NULL,
		[format] [varchar](20) NOT NULL CONSTRAINT [df_dm_ipListSource_format] DEFAULT ('cidr'),
		[listFilter] [varchar](100) NULL,
		[matchOrder] [int] NOT NULL CONSTRAINT [df_dm_ipListSource_matchOrder] DEFAULT (50),
		[refreshHours] [int] NOT NULL CONSTRAINT [df_dm_ipListSource_refreshHours] DEFAULT (24),
		[isEnabled] [bit] NOT NULL CONSTRAINT [df_dm_ipListSource_isEnabled] DEFAULT (1),
		[isSeed] [bit] NOT NULL CONSTRAINT [df_dm_ipListSource_isSeed] DEFAULT (0),
		[lastAttempt] [datetime] NULL,
		[lastSuccess] [datetime] NULL,
		[lastStatus] [varchar](1000) NULL,
		[lastCount] [int] NULL,
		[dateAdded] [datetime] NOT NULL CONSTRAINT [df_dm_ipListSource_dateAdded] DEFAULT (getdate())
	)
	CREATE UNIQUE NONCLUSTERED INDEX [ix_dm_ipListSource_listName] ON [dbo].[dm_ipListSource] ([listName])
END
GO
