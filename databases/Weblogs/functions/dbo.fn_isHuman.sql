-- ================================================================================================
-- Weblogs.dbo.fn_isHuman
--
-- 1 if a user agent looks like a person, 0 if a bot. The rules live in dm_userAgentRule; see
-- fn_classifyUserAgent. (Until December 2026 this function held a fixed list of patterns; those
-- patterns are now rules, seeded by pr_botDetection_seed.)
--
-- select dbo.fn_isHuman('Mozilla')
-- ================================================================================================
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE function [dbo].[fn_isHuman](@cMachineType varchar(2000))
returns bit
as
begin
	return (select top 1 isHuman from dbo.fn_classifyUserAgent(@cMachineType))
end
GO
