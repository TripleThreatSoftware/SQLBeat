-- ================================================================================================
-- Weblogs.dbo.fn_ipListMatch
--
-- The name of the first enabled list in dm_ipListSource (by matchOrder) whose ranges contain an
-- address, limited to a comma-separated list of categories, or NULL. Takes the 16-byte form
-- from fn_ipToBinary. For checking a handful of addresses; pr_clientIP_classify does the same
-- lookup set-based for whole batches.
--
-- select dbo.fn_ipListMatch(dbo.fn_ipToBinary('66.249.66.1'), 'search,ai,fetcher,monitoring')
-- ================================================================================================
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE function [dbo].[fn_ipListMatch] (@bIP binary(16), @cCategories varchar(200))
returns varchar(100)
as
begin
	if @bIP is null
		return null

	return (
		select top 1 s.listName
			from dm_ipListSource s (nolock)
			cross apply (
				select top 1 m.rangeEnd
					from dm_ipListRangeMerged m (nolock)
					where m.ukey_source = s.ukey
						and m.rangeStart <= @bIP
					order by m.rangeStart desc
				) m
			where s.isEnabled = 1
				and m.rangeEnd >= @bIP
				and ',' + replace(@cCategories, ' ', '') + ',' like '%,' + s.category + ',%'
			order by s.matchOrder, s.ukey
		)
end
GO
