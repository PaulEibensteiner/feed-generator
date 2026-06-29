from . import feed

algos = {}
if feed.uri:
    algos = {
        feed.uri: feed.handler
    }
