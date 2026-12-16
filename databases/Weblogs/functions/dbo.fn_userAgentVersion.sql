-- ================================================================================================
-- Weblogs.dbo.fn_userAgentVersion
--
-- The major version number after a token in a user agent, or NULL.
--
-- select dbo.fn_userAgentVersion('Mozilla/5.0+(Windows+NT+10.0)+Chrome/131.0.0.0+Safari/537.36', 'Chrome/')   -- 131
-- ================================================================================================
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE function [dbo].[fn_userAgentVersion] (@cUserAgent varchar(2000), @cToken varchar(50))
returns int
as
begin
	declare @nStart int = charindex(@cToken, @cUserAgent)
	if @nStart = 0
		return null
	set @nStart = @nStart + len(@cToken)
	-- the digits up to the first non-digit; none, or too many for an int, is NULL
	declare @cDigits varchar(12) = substring(@cUserAgent, @nStart, patindex('%[^0-9]%', substring(@cUserAgent, @nStart, 12) + 'x') - 1)
	if len(@cDigits) not between 1 and 9
		return null
	return convert(int, @cDigits)
end
GO
