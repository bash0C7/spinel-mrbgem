Rubicure::Girl.sleep_sec = 0
p Precure.smile.title
p Precure.smile.girls.map { |g| g.precure_name }
yayoi = Cure.peace
p yayoi.name
yayoi.transform!
p yayoi.name
p yayoi.attack!
yayoi.humanize!
p yayoi.name
p Cure.miracle.name
p Precure.all_stars("2013-10-26").count
p Precure.dream_stars.count
p Cure.twinkle.has_birthday?
p Cure.peace.yellow?
p Precure.maho_girls.title
begin
  Cure.peace.attack!
rescue => e
  p [e.class, e.message]
end
