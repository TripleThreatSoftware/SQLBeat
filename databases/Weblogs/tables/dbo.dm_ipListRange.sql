-- ================================================================================================
-- Weblogs.dbo.dm_ipListRange
--
-- The CIDR ranges on each list in dm_ipListSource, as published. rangeStart and rangeEnd are
-- 16-byte addresses: IPv6 as is, IPv4 mapped into IPv6 (::ffff:a.b.c.d), so one comparison
-- works for both. firstSeen and lastSeen record when a range appeared on, and was last seen on,
-- its list. Lookups use dm_ipListRangeMerged, which pr_ipLists_merge rebuilds from this table.
-- ================================================================================================
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
IF OBJECT_ID(N'dbo.dm_ipListRange', N'U') IS NULL
BEGIN
	CREATE TABLE [dbo].[dm_ipListRange](
		[ukey] [bigint] IDENTITY(1,1) NOT NULL,
		[ukey_source] [int] NOT NULL,
		[cidr] [varchar](60) NOT NULL,
		[ipVersion] [tinyint] NOT NULL,
		[rangeStart] [binary](16) NOT NULL,
		[rangeEnd] [binary](16) NOT NULL,
		[firstSeen] [datetime] NOT NULL CONSTRAINT [df_dm_ipListRange_firstSeen] DEFAULT (getdate()),
		[lastSeen] [datetime] NOT NULL CONSTRAINT [df_dm_ipListRange_lastSeen] DEFAULT (getdate())
	)
	CREATE CLUSTERED INDEX [ix_dm_ipListRange_source_start] ON [dbo].[dm_ipListRange] ([ukey_source], [rangeStart], [rangeEnd])
	CREATE NONCLUSTERED INDEX [ix_dm_ipListRange_source_cidr] ON [dbo].[dm_ipListRange] ([ukey_source], [cidr])
END
GO
