-- ================================================================================================
-- Weblogs.dbo.fn_botSetting
--
-- A numeric bot-detection setting from Notification.dbo.dm_settings, or @nDefault when it is
-- missing or not a number. pr_botDetection_seed adds the settings with their defaults:
--   Bot Detection - Unblock Residential After Days    30
--   Bot Detection - Datacenter IPs Are Not Human      1
--   Bot Detection - Outdated Browser Versions         24
--   Bot Detection - Reclassify IP After Days          7
--   Bot Detection - Chrome Major Version              maintained by pr_userAgents_reclassify
--   Bot Detection - Firefox Major Version             maintained by pr_userAgents_reclassify
-- ================================================================================================
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE function [dbo].[fn_botSetting] (@cName varchar(200), @nDefault int)
returns int
as
begin
	return isnull((
		-- digits only (with an optional leading minus), so CONVERT can't fail; works at any
		-- compatibility level (TRY_CONVERT needs 110 or later)
		select top 1 case
				when v.cValue <> '' and v.cValue not like '%[^0-9]%' and len(v.cValue) <= 9 then convert(int, v.cValue)
				when v.cValue like '-%' and len(v.cValue) between 2 and 10 and substring(v.cValue, 2, 20) not like '%[^0-9]%' then convert(int, v.cValue)
			end
			from notification.dbo.dm_settings (nolock)
				cross apply (select ltrim(rtrim(convert(varchar(100), settingValue))) as cValue) v
			where settingName = @cName
			order by ukey desc
		), @nDefault)
end
GO
