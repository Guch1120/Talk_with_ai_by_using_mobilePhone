"""Publish finalized dialogue from stdin on two ROS 2 String topics."""

import json
import sys

import rclpy
from std_msgs.msg import String


def main():
    rclpy.init()
    node = rclpy.create_node("talk_with_ai_dialogue")
    transcript = node.create_publisher(String, "talk_with_ai/transcript", 10)
    reply = node.create_publisher(String, "talk_with_ai/reply", 10)
    try:
        for line in sys.stdin:
            event = json.loads(line)
            transcript.publish(String(data=event["transcript"]))
            reply.publish(String(data=event["reply"]))
            rclpy.spin_once(node, timeout_sec=0)
    finally:
        node.destroy_node()
        rclpy.try_shutdown()


if __name__ == "__main__":
    main()
