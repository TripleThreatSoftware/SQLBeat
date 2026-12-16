-- ================================================================================================
-- Weblogs.dbo.pr_ipLists_merge
--
-- Rebuilds dm_ipListRangeMerged for one list: its ranges with overlapping ranges combined, so
-- each address falls in at most one merged range per list. Called by pr_ipLists_refresh and
-- pr_ipList_addManual after a list changes.
--
-- exec pr_ipLists_merge 1
-- ================================================================================================
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE procedure [dbo].[pr_ipLists_merge] (@nUkeySource int)
as
begin
	set nocount on

	begin transaction

	delete from dm_ipListRangeMerged where ukey_source = @nUkeySource

	-- gaps and islands: a range starts a new island unless it begins inside an earlier range
	;with ordered as (
		select rangeStart, rangeEnd,
			max(rangeEnd) over (order by rangeStart, rangeEnd rows between unbounded preceding and 1 preceding) as previousEnd
			from dm_ipListRange (nolock)
			where ukey_source = @nUkeySource
		),
	islands as (
		select rangeStart, rangeEnd,
			sum(case when previousEnd is null or rangeStart > previousEnd then 1 else 0 end)
				over (order by rangeStart, rangeEnd rows unbounded preceding) as island
			from ordered
		)
	insert into dm_ipListRangeMerged (ukey_source, rangeStart, rangeEnd)
	select @nUkeySource, min(rangeStart), max(rangeEnd)
		from islands
		group by island

	commit transaction
end
GO
