LET $max_age = "1d";
LET $result_limit = 1000;

LET $max_age = <duration>$max_age;

(
    SELECT subject, likeCount FROM like_count_view 
    WHERE likeCount > 2 AND
    subject.createdAt > (time::now() - $max_age)
    -- AND record::table(subject) = 'post'
    order by likeCount desc limit $result_limit
).subject;