-- ================================================================================================
-- Weblogs.dbo.pr_ipList_addManual
--
-- Adds an address or CIDR block to a hand-maintained list, creating the list if needed. Use the
-- 'Allow list' list for your own offices and services, so they are never blocked or counted as
-- bots:
--
-- exec pr_ipList_addManual 'Allow list', '203.0.113.10'
-- exec pr_ipList_addManual 'Allow list', '198.51.100.0/24'
--
-- To remove one: delete from dm_ipListRange where cidr = '203.0.113.10/32' and ukey_source =
-- (select ukey from dm_ipListSource where listName = 'Allow list'), then exec pr_ipLists_merge
-- with that ukey_source.
-- ================================================================================================
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE procedure [dbo].[pr_ipList_addManual] (@cListName varchar(100), @cCidr varchar(100), @cCategory varchar(30) = 'allow')
as
begin
	set nocount on
	declare @nUkeySource int

	if not exists (select 1 from dbo.fn_cidrToRange(@cCidr))
	begin
		raiserror('''%s'' is not a valid address or CIDR block.', 16, 1, @cCidr)
		return 1
	end

	set @nUkeySource = (select ukey from dm_ipListSource (nolock) where listName = @cListName)
	if @nUkeySource is null
	begin
		insert into dm_ipListSource (listName, category, format, matchOrder, refreshHours)
		values (@cListName, @cCategory, 'manual', case @cCategory when 'private' then 1 when 'allow' then 2 else 50 end, 0)
		set @nUkeySource = scope_identity()
	end
	else if (select format from dm_ipListSource (nolock) where ukey = @nUkeySource) <> 'manual'
	begin
		raiserror('List ''%s'' is downloaded, not maintained by hand.', 16, 1, @cListName)
		return 1
	end

	insert into dm_ipListRange (ukey_source, cidr, ipVersion, rangeStart, rangeEnd)
	select @nUkeySource, r.cidr, r.ipVersion, r.rangeStart, r.rangeEnd
		from dbo.fn_cidrToRange(@cCidr) r
		where not exists (select 1 from dm_ipListRange x (nolock) where x.ukey_source = @nUkeySource and x.cidr = r.cidr)

	update dm_ipListSource
		set lastSuccess = getdate(), lastCount = (select count(*) from dm_ipListRange (nolock) where ukey_source = @nUkeySource), lastStatus = 'OK'
		where ukey = @nUkeySource

	exec pr_ipLists_merge @nUkeySource
	return 0
end
GO
