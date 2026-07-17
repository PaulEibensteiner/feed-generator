let $limit = 3;

SELECT subject, likeCount FROM like_count_view 
    WHERE likeCount > 1 AND
    subject.createdAt > (time::now() - 24h) AND 
    record::table(subject) = 'post'
    order by likeCount desc limit $limit;