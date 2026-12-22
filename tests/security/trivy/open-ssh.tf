# expect: AWS-0107
resource "aws_security_group" "bad" {
  name        = "bad"
  description = "negative fixture: SSH open to the world"
  ingress {
    description = "ssh"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }
}
