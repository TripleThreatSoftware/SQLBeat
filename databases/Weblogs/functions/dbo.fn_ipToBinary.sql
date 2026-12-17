-- ================================================================================================
-- Weblogs.dbo.fn_ipToBinary
--
-- An IPv4 or IPv6 address as 16 bytes, so that addresses of both kinds sort and compare in one
-- column: IPv6 as is, IPv4 mapped into IPv6 (::ffff:a.b.c.d). Accepts compressed IPv6 (::),
-- an embedded IPv4 tail (::ffff:1.2.3.4), brackets and a zone suffix (%eth0), and a port on an
-- IPv4 address or a bracketed IPv6 one (1.2.3.4:51234, [2001:db8::1]:443), as reverse proxies write
-- them, and a whole X-Forwarded-For list (the first address is the client's). Returns NULL for
-- anything that is not a valid address.
--
-- select dbo.fn_ipToBinary('66.249.66.1')          -- 0x00000000000000000000FFFF42F94201
-- select dbo.fn_ipToBinary('2001:4860:4801:10::1')
-- select dbo.fn_ipToBinary('203.0.113.10:59426')   -- the same as '203.0.113.10'
-- ================================================================================================
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE function [dbo].[fn_ipToBinary] (@cIP varchar(100))
returns binary(16)
as
begin
	declare @cHead varchar(100), @cTail varchar(100), @cGroup varchar(100), @cWork varchar(100)
	declare @cHeadHex varchar(40) = '', @cTailHex varchar(40) = '', @cV4 varchar(100)
	declare @nPos int, @nDouble int, @nHeadGroups int = 0, @nTailGroups int = 0, @nPass int
	declare @bV4 binary(16)

	set @cIP = ltrim(rtrim(isnull(@cIP, '')))
	-- a whole X-Forwarded-For list ('client, proxy1, proxy2'), as older rows hold: the client
	if charindex(',', @cIP) > 0
		set @cIP = ltrim(rtrim(left(@cIP, charindex(',', @cIP) - 1)))
	-- '[v6]' or '[v6]:port': the address inside the brackets
	if left(@cIP, 1) = '[' and charindex(']', @cIP) > 2
		set @cIP = substring(@cIP, 2, charindex(']', @cIP) - 2)
	-- 'a.b.c.d:port', as a reverse proxy writes X-Forwarded-For: drop the port
	if len(@cIP) - len(replace(@cIP, ':', '')) = 1 and charindex('.', @cIP) between 2 and charindex(':', @cIP)
		set @cIP = left(@cIP, charindex(':', @cIP) - 1)
	if charindex('%', @cIP) > 0
		set @cIP = left(@cIP, charindex('%', @cIP) - 1)
	if @cIP = ''
		return null

	-- IPv4: four decimal octets, 0 to 255
	if charindex(':', @cIP) = 0
	begin
		if @cIP like '%[^0-9.]%'
			or len(@cIP) - len(replace(@cIP, '.', '')) <> 3
			or @cIP like '%..%' or left(@cIP, 1) = '.' or right(@cIP, 1) = '.'
			or len(parsename(@cIP, 4)) > 3 or len(parsename(@cIP, 3)) > 3 or len(parsename(@cIP, 2)) > 3 or len(parsename(@cIP, 1)) > 3
			return null

		-- every octet is now one to three digits, so CONVERT is safe (a separate statement, because
		-- SQL Server doesn't promise to evaluate the checks above before these)
		if convert(int, parsename(@cIP, 4)) > 255 or convert(int, parsename(@cIP, 3)) > 255
			or convert(int, parsename(@cIP, 2)) > 255 or convert(int, parsename(@cIP, 1)) > 255
			return null

		return convert(binary(16), 0x00000000000000000000FFFF
			+ convert(binary(1), convert(tinyint, parsename(@cIP, 4)))
			+ convert(binary(1), convert(tinyint, parsename(@cIP, 3)))
			+ convert(binary(1), convert(tinyint, parsename(@cIP, 2)))
			+ convert(binary(1), convert(tinyint, parsename(@cIP, 1))))
	end

	-- IPv6
	if @cIP like '%[^0-9a-fA-F:.]%'
		return null

	-- an embedded IPv4 tail becomes the last two hex groups
	if charindex('.', @cIP) > 0
	begin
		set @nPos = len(@cIP) - charindex(':', reverse(@cIP)) + 1	-- the last colon
		set @cV4 = substring(@cIP, @nPos + 1, 100)
		set @bV4 = dbo.fn_ipToBinary(@cV4)
		if @bV4 is null or charindex(':', @cV4) > 0
			return null
		set @cIP = left(@cIP, @nPos)
			+ convert(varchar(4), substring(@bV4, 13, 2), 2) + ':'
			+ convert(varchar(4), substring(@bV4, 15, 2), 2)
	end

	-- at most one '::'
	set @nDouble = charindex('::', @cIP)
	if @nDouble > 0 and charindex('::', @cIP, @nDouble + 1) > 0
		return null

	if @nDouble > 0
	begin
		set @cHead = left(@cIP, @nDouble - 1)
		set @cTail = substring(@cIP, @nDouble + 2, 100)
	end
	else
	begin
		set @cHead = @cIP
		set @cTail = ''
	end

	-- each side: groups of one to four hex digits separated by single colons
	set @nPass = 1
	while @nPass <= 2
	begin
		set @cWork = case when @nPass = 1 then @cHead else @cTail end

		while len(@cWork) > 0
		begin
			set @nPos = charindex(':', @cWork)
			if @nPos = 0
			begin
				set @cGroup = @cWork
				set @cWork = ''
			end
			else
			begin
				set @cGroup = left(@cWork, @nPos - 1)
				set @cWork = substring(@cWork, @nPos + 1, 100)
				if @cWork = ''
					return null	-- a trailing single colon
			end

			if len(@cGroup) not between 1 and 4
				return null

			if @nPass = 1
			begin
				set @cHeadHex = @cHeadHex + right('0000' + @cGroup, 4)
				set @nHeadGroups = @nHeadGroups + 1
			end
			else
			begin
				set @cTailHex = @cTailHex + right('0000' + @cGroup, 4)
				set @nTailGroups = @nTailGroups + 1
			end
		end

		set @nPass = @nPass + 1
	end

	if (@nDouble = 0 and @nHeadGroups <> 8) or (@nDouble > 0 and @nHeadGroups + @nTailGroups > 7)
		return null

	return convert(binary(16), @cHeadHex + replicate('0000', 8 - @nHeadGroups - @nTailGroups) + @cTailHex, 2)
end
GO
