-- ================================================================================================
-- Weblogs.dbo.dm_ipListRangeMerged
--
-- Each list's ranges with overlaps merged, so that no two ranges of one list overlap. That lets
-- an address be looked up with a single seek per list: the last range starting at or below it
-- either contains it or nothing does. Rebuilt by pr_ipLists_merge whenever a list changes.
-- ================================================================================================
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
IF OBJECT_ID(N'dbo.dm_ipListRangeMerged', N'U') IS NULL
BEGIN
	CREATE TABLE [dbo].[dm_ipListRangeMerged](
		[ukey_source] [int] NOT NULL,
		[rangeStart] [binary](16) NOT NULL,
		[rangeEnd] [binary](16) NOT NULL,
		CONSTRAINT [pk_dm_ipListRangeMerged] PRIMARY KEY CLUSTERED ([ukey_source], [rangeStart])
	)
END
GO
